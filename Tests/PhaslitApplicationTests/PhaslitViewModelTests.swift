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

@Suite("PhaslitViewModel Tests")
@MainActor
struct PhaslitViewModelTests {
    @Test("Initializes synchronized with parameter store and publishes all parameter edits lock-free")
    func parameterSynchronizationWithStore() {
        let initial = SpatialParameters(
            pan: -0.25, width: 0.5, mode: .cut, depth: 0.75, monoMonitor: true, bypass: false)
        let store = SpatialParameterStore(initial: initial)
        let backend = MockAudioBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: backend),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.parameters == initial)
        #expect(store.tryLoadRealtime() == initial)

        viewModel.pan = 0.6
        viewModel.width = 0.85
        viewModel.depth = 0.4
        viewModel.mode = .isolate
        viewModel.monoMonitor = false
        viewModel.bypass = true
        viewModel.hpfEnabled = true
        viewModel.hpfFrequencyHz = 250.0
        viewModel.lpfEnabled = true
        viewModel.lpfFrequencyHz = 8_500.0

        let expected = SpatialParameters(
            pan: 0.6,
            width: 0.85,
            mode: .isolate,
            depth: 0.4,
            monoMonitor: false,
            bypass: true,
            hpfEnabled: true,
            hpfFrequencyHz: 250.0,
            lpfEnabled: true,
            lpfFrequencyHz: 8_500.0
        )
        #expect(viewModel.parameters == expected)
        #expect(store.tryLoadRealtime() == expected)

        // Out-of-range and non-finite inputs are safely sanitized before storing.
        viewModel.pan = .nan
        viewModel.width = -5.0
        viewModel.depth = 3.0
        viewModel.hpfFrequencyHz = .nan
        viewModel.lpfFrequencyHz = 99_000.0
        #expect(viewModel.pan == SpatialParameters.defaultPan)
        #expect(viewModel.width == SpatialParameters.widthRange.lowerBound)
        #expect(viewModel.depth == SpatialParameters.depthRange.upperBound)
        #expect(viewModel.hpfFrequencyHz == SpatialParameters.defaultHPFFrequencyHz)
        #expect(viewModel.lpfFrequencyHz == SpatialParameters.frequencyRange.upperBound)
        #expect(store.tryLoadRealtime() == viewModel.parameters)
    }

    @Test("Pan center reset and formatting helpers behave deterministically")
    func panResetAndFormatting() {
        let store = SpatialParameterStore()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        #expect(viewModel.isPanCentered)
        #expect(viewModel.formattedPan == "C (0.00)")
        #expect(viewModel.formattedWidth == "0.35")
        #expect(viewModel.formattedDepth == "100%")

        viewModel.pan = -0.75
        #expect(!viewModel.isPanCentered)
        #expect(viewModel.formattedPan == "L 0.75")

        viewModel.pan = 0.5
        #expect(viewModel.formattedPan == "R 0.50")

        // Negative values within center tolerance avoid "-0.00".
        #expect(PhaslitViewModel.formatPan(-0.001) == "C (0.00)")
        #expect(PhaslitViewModel.formatDepth(0.5) == "50%")
        #expect(PhaslitViewModel.formatSampleRate(48_000) == "48 kHz")
        #expect(PhaslitViewModel.formatSampleRate(44_100) == "44.1 kHz")
        #expect(PhaslitViewModel.formatSampleRate(96_000) == "96 kHz")
        #expect(PhaslitViewModel.formatSampleRate(0).isEmpty)

        viewModel.resetPan()
        #expect(viewModel.isPanCentered)
        #expect(viewModel.pan == 0.0)
        #expect(store.tryLoadRealtime()?.pan == 0.0)
    }

    @Test("Makeup gain edits clamp, format in dB, reset to 0 dB, and publish to both live and file modes")
    func makeupGainControlsFormattingAndReset() {
        let store = SpatialParameterStore()
        let liveBackend = MockAudioBackend()
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        #expect(viewModel.makeupGainDb == 0.0)
        #expect(viewModel.isMakeupGainDefault)
        #expect(viewModel.formattedMakeupGain == "+0.0 dB")
        #expect(store.tryLoadRealtime()?.makeupGainDb == 0.0)

        // Updating makeup gain updates parameters and lock-free store immediately.
        viewModel.makeupGainDb = 4.5
        #expect(viewModel.makeupGainDb == 4.5)
        #expect(!viewModel.isMakeupGainDefault)
        #expect(viewModel.formattedMakeupGain == "+4.5 dB")
        #expect(store.tryLoadRealtime()?.makeupGainDb == 4.5)

        // Switching to file playback mode preserves makeup gain and continues publishing to shared store.
        viewModel.selectInputMode(.filePlayback)
        #expect(viewModel.makeupGainDb == 4.5)
        viewModel.makeupGainDb = 7.25
        #expect(store.tryLoadRealtime()?.makeupGainDb == 7.25)

        // Out-of-range and non-finite values are clamped / sanitized safely.
        viewModel.makeupGainDb = -3.0
        #expect(viewModel.makeupGainDb == SpatialParameters.makeupGainRange.lowerBound)
        #expect(viewModel.isMakeupGainDefault)
        #expect(store.tryLoadRealtime()?.makeupGainDb == 0.0)

        viewModel.makeupGainDb = 24.0
        #expect(viewModel.makeupGainDb == SpatialParameters.makeupGainRange.upperBound)
        #expect(viewModel.formattedMakeupGain == "+12.0 dB")
        #expect(!viewModel.isMakeupGainDefault)
        #expect(store.tryLoadRealtime()?.makeupGainDb == 12.0)

        viewModel.makeupGainDb = .nan
        #expect(viewModel.makeupGainDb == SpatialParameters.defaultMakeupGainDb)
        viewModel.makeupGainDb = .infinity
        #expect(viewModel.makeupGainDb == SpatialParameters.defaultMakeupGainDb)

        // Formatting helper handles rounding, negative zero, clamping, and non-finite inputs cleanly.
        #expect(PhaslitViewModel.formatMakeupGain(0.0) == "+0.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(-0.0) == "+0.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(0.04) == "+0.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(3.56) == "+3.6 dB")
        #expect(PhaslitViewModel.formatMakeupGain(12.0) == "+12.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(-5.0) == "+0.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(99.0) == "+12.0 dB")
        #expect(PhaslitViewModel.formatMakeupGain(.nan) == "+0.0 dB")

        // Reset restores 0.0 dB and updates real-time store immediately.
        viewModel.makeupGainDb = 6.0
        #expect(!viewModel.isMakeupGainDefault)
        viewModel.resetMakeupGain()
        #expect(viewModel.makeupGainDb == 0.0)
        #expect(viewModel.isMakeupGainDefault)
        #expect(viewModel.formattedMakeupGain == "+0.0 dB")
        #expect(store.tryLoadRealtime()?.makeupGainDb == 0.0)
    }

    @Test("Makeup gain integrates with user presets, selection matching, and restart persistence")
    func makeupGainPresetAndPersistenceIntegration() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        let parameterStore = SpatialParameterStore()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: parameterStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        viewModel.pan = -0.35
        viewModel.makeupGainDb = 5.5
        let saved = try viewModel.saveCurrentAsPreset(name: "Boosted Isolation")
        #expect(saved.parameters.makeupGainDb == 5.5)
        #expect(viewModel.selectedPresetID == saved.id)

        // Switching to a built-in preset resets makeup gain to 0 dB.
        let vocalIsolate = try #require(viewModel.builtInPresets.first { $0.name == "Vocal Isolate" })
        #expect(viewModel.applyPreset(id: vocalIsolate.id))
        #expect(viewModel.makeupGainDb == 0.0)
        #expect(parameterStore.tryLoadRealtime()?.makeupGainDb == 0.0)

        // Re-applying the user preset restores makeup gain while preserving bypass state.
        viewModel.bypass = true
        #expect(viewModel.applyPreset(id: saved.id))
        #expect(viewModel.bypass)
        #expect(viewModel.makeupGainDb == 5.5)
        #expect(parameterStore.tryLoadRealtime()?.makeupGainDb == 5.5)
        #expect(viewModel.selectedPresetID == saved.id)

        // Editing makeup gain manually diverges from the active preset and switches selection to custom.
        viewModel.makeupGainDb = 6.5
        #expect(viewModel.selectedPresetID == nil)

        // Overwriting user preset updates stored makeup gain and re-selects the preset.
        let updated = try viewModel.overwriteUserPreset(id: saved.id)
        #expect(updated.parameters.makeupGainDb == 6.5)
        #expect(viewModel.selectedPresetID == saved.id)

        // Simulate app restart and confirm both active parameters and user preset restore makeup gain.
        let restartedStore = SpatialParameterStore()
        let restarted = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: restartedStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restarted.shutdown() }

        #expect(restarted.makeupGainDb == 6.5)
        #expect(restarted.formattedMakeupGain == "+6.5 dB")
        #expect(restartedStore.tryLoadRealtime()?.makeupGainDb == 6.5)
        #expect(restarted.selectedPresetID == saved.id)
        #expect(restarted.userPresets.first?.parameters.makeupGainDb == 6.5)
    }

    @Test("Operational status transitions accurately between stopped, active, bypassed, and reconfiguring")
    func operationalStatusTransitions() {
        let store = SpatialParameterStore()
        let backend = MockAudioBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: backend),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        #expect(viewModel.operationalStatus == .stopped)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.operationalStatus.label == "Stopped")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.operationalStatus.label == "停止中")
        }

        // Toggling bypass while stopped keeps status stopped and preserves bypass for next start.
        viewModel.toggleBypass()
        #expect(viewModel.bypass)
        #expect(viewModel.operationalStatus == .stopped)

        viewModel.start()
        #expect(viewModel.isRunning)
        #expect(viewModel.operationalStatus == .bypassed)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.operationalStatus.label == "Bypass")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.operationalStatus.label == "原音比較中")
        }
        #expect(store.tryLoadRealtime()?.bypass == true)
        #expect(backend.createdSessions.count == 1)

        // Toggling bypass while running updates status and DSP store without restarting the capture session.
        viewModel.toggleBypass()
        #expect(!viewModel.bypass)
        #expect(viewModel.operationalStatus == .active)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.operationalStatus.label == "Active")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.operationalStatus.label == "稼働中")
        }
        #expect(store.tryLoadRealtime()?.bypass == false)
        #expect(backend.createdSessions.count == 1)
        #expect(backend.createdSessions[0].teardownCount == 0)

        viewModel.toggleBypass()
        #expect(viewModel.operationalStatus == .bypassed)
        #expect(backend.createdSessions.count == 1)

        viewModel.stop()
        #expect(viewModel.operationalStatus == .stopped)
        #expect(backend.createdSessions[0].teardownCount == 1)

        // Restarting resumes with the preserved bypass state.
        viewModel.start()
        #expect(viewModel.operationalStatus == .bypassed)
        #expect(backend.createdSessions.count == 2)
    }

    @Test("Rapid sequential Start, Stop, and Bypass toggles maintain consistent state without leaks")
    func rapidStartStopBypassConsistency() {
        let store = SpatialParameterStore()
        let backend = MockAudioBackend()
        let engine = ProcessTapAudioEngine(backend: backend)
        let viewModel = PhaslitViewModel(
            engine: engine,
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        for step in 0..<60 {
            switch step % 5 {
            case 0:
                viewModel.toggleCapture()
            case 1:
                viewModel.toggleBypass()
            case 2:
                viewModel.pan = Float(step % 11 - 5) * 0.2
                viewModel.toggleBypass()
            case 3:
                viewModel.start()
            default:
                viewModel.stop()
            }

            #expect(viewModel.engineState == engine.state)
            #expect(store.tryLoadRealtime() == viewModel.parameters)

            let expectedStatus: OperationalStatus
            if !viewModel.isRunning {
                expectedStatus = .stopped
            } else if viewModel.bypass {
                expectedStatus = .bypassed
            } else {
                expectedStatus = .active
            }
            #expect(viewModel.operationalStatus == expectedStatus)
        }

        viewModel.stop()
        #expect(viewModel.operationalStatus == .stopped)
        #expect(!backend.createdSessions.isEmpty)
        for session in backend.createdSessions {
            #expect(session.teardownCount == 1)
        }
    }

    @Test("Source refresh, active switching, error recovery, and shutdown behave reliably")
    func sourceManagementErrorRecoveryAndShutdown() {
        let musicIdle = AudioProcess(
            id: 10,
            pid: 1_000,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: false
        )
        let musicPlaying = AudioProcess(
            id: 10,
            pid: 1_000,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )
        let browser = AudioProcess(
            id: 20,
            pid: 2_000,
            bundleID: "com.apple.Safari",
            name: "Safari",
            isRunning: true,
            isRunningOutput: true
        )

        let processListBox = LockedBox<[AudioProcess]>([musicIdle, browser])
        let observerStopCount = LockedBox<Int>(0)
        let backend = MockAudioBackend()
        let store = SpatialParameterStore()

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: backend),
            parameterStore: store,
            processFetcher: { processListBox.value },
            observerStarter: { _ in
                {
                    observerStopCount.value += 1
                }
            }
        )

        viewModel.startObservingProcesses()
        #expect(viewModel.processes == [musicIdle, browser])

        // Select Music while stopped, then refresh with updated playing state.
        viewModel.selectSource(.process(musicIdle))
        processListBox.value = [musicPlaying, browser]
        viewModel.refreshProcesses()
        #expect(viewModel.selectedSource == .process(musicPlaying))

        // Start capture and switch source while running.
        viewModel.start()
        #expect(viewModel.activeSourceName == "Music")
        #expect(viewModel.activeOutputDeviceName == "Studio Headphones")
        #expect(viewModel.activeOutputSampleRateText == "48 kHz")
        #expect(backend.createdSessions.count == 1)

        viewModel.selectSource(.process(browser))
        #expect(backend.createdSessions.count == 2)
        #expect(backend.createdSessions[0].teardownCount == 1)
        #expect(viewModel.activeSourceName == "Safari")

        // If the running process disappears from the list, keep an orphaned entry so Picker remains valid.
        processListBox.value = [musicPlaying]
        viewModel.refreshProcesses()
        #expect(viewModel.orphanedSelectedProcess == browser)

        // Failed source switch stops cleanly and exposes an error message.
        backend.nextError = AudioCaptureError.tapCreationFailed(status: -1)
        viewModel.selectSource(.systemAudio)
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.shouldShowPermissionGuidance)
        #expect(backend.createdSessions[1].teardownCount == 1)

        viewModel.dismissError()
        #expect(viewModel.errorMessage == nil)

        // Stopped orphaned selection falls back to systemAudio on refresh.
        viewModel.selectSource(.process(browser))
        viewModel.refreshProcesses()
        #expect(viewModel.selectedSource == .systemAudio)

        // Shutdown stops both observer and active audio session.
        viewModel.start()
        #expect(viewModel.isRunning)
        #expect(!viewModel.shouldShowPermissionGuidance)
        viewModel.shutdown()
        #expect(viewModel.operationalStatus == .stopped)
        #expect(observerStopCount.value == 1)
        #expect(backend.createdSessions.last?.teardownCount == 1)
    }

    @Test("Permission denied guidance, settings deep-link, and recovery behave safely without crashing")
    func permissionGuidanceAndRecoveryFlow() {
        let store = SpatialParameterStore()
        let backend = MockAudioBackend()
        let permissionChecker = MockPermissionChecker(status: .denied)
        let openedURLs = LockedBox<[URL]>([])
        let shouldOpenSucceed = LockedBox<Bool>(true)

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: backend),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            permissionChecker: permissionChecker,
            urlOpener: { url in
                openedURLs.value.append(url)
                return shouldOpenSucceed.value
            }
        )

        // Denied permission surfaces guidance immediately without crashing.
        #expect(viewModel.shouldShowPermissionGuidance)
        #expect(viewModel.operationalStatus == .stopped)

        // Opening System Settings routes to Privacy_ScreenCapture URL.
        #expect(viewModel.openAudioCaptureSettings())
        #expect(openedURLs.value.count == 1)
        #expect(openedURLs.value[0] == permissionChecker.systemSettingsURL)

        // Failed settings open produces fallback error rather than crashing.
        shouldOpenSucceed.value = false
        #expect(!viewModel.openAudioCaptureSettings())
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.errorRecoverySuggestion != nil)

        // Permission error during start keeps guidance visible.
        backend.nextError = AudioCaptureError.permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError))
        viewModel.start()
        #expect(viewModel.shouldShowPermissionGuidance)
        #expect(viewModel.operationalStatus == .stopped)

        // Returning to app after granting permission clears guidance automatically.
        permissionChecker.status = .granted
        viewModel.handleApplicationDidBecomeActive()
        #expect(!viewModel.shouldShowPermissionGuidance)
        #expect(viewModel.permissionStatus == .granted)

        // Retry starts capture cleanly.
        viewModel.retryAfterPermissionGrant()
        #expect(viewModel.isRunning)
        #expect(viewModel.permissionStatus == .granted)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("Device switch reconfiguration, failure handling, and target process termination update UI state cleanly")
    func deviceReconfigurationAndTargetProcessTermination() {
        let store = SpatialParameterStore()
        let speakers = AudioOutputDevice(id: 1, uid: "Speakers", name: "Built-in Speakers", sampleRate: 48_000)
        let dac = AudioOutputDevice(id: 2, uid: "USBDAC", name: "USB DAC", sampleRate: 96_000)
        let music = AudioProcess(
            id: 42,
            pid: 4_200,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        let processListBox = LockedBox<[AudioProcess]>([music])
        let backend = MockAudioBackend(outputDevice: speakers)
        let engine = ProcessTapAudioEngine(backend: backend)
        let viewModel = PhaslitViewModel(
            engine: engine,
            parameterStore: store,
            processFetcher: { processListBox.value },
            observerStarter: { _ in {} }
        )

        viewModel.startObservingProcesses()
        viewModel.selectSource(.process(music))
        viewModel.start()
        #expect(viewModel.operationalStatus == .active)

        // Transition into reconfiguring state keeps stop action active and shows reconnecting badge.
        viewModel.handleEngineEvent(
            .stateChanged(.reconfiguring(source: .process(music), reason: .defaultOutputDeviceChanged))
        )
        #expect(viewModel.operationalStatus == .reconfiguring)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.operationalStatus.label == "Reconnecting…")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.operationalStatus.label == "再接続中…")
        }
        #expect(viewModel.isReconfiguring)
        #expect(viewModel.isActive)

        // Reconfiguration completion displays an informative notice with device name and sample rate.
        viewModel.handleEngineEvent(.reconfigured(reason: .defaultOutputDeviceChanged, outputDevice: dac))
        #expect(viewModel.statusNotice?.contains("USB DAC") == true)
        #expect(viewModel.statusNotice?.contains("96 kHz") == true)
        #expect(viewModel.errorMessage == nil)

        viewModel.dismissStatusNotice()
        #expect(viewModel.statusNotice == nil)

        // Target app termination resets selection to systemAudio, refreshes process list, and returns to stopped.
        processListBox.value = []
        engine.stop()
        viewModel.handleEngineEvent(.targetProcessTerminated(music))
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.selectedSource == .systemAudio)
        #expect(viewModel.processes.isEmpty)
        #expect(viewModel.statusNotice?.contains("Music") == true)

        // Reconfiguration failure exposes error message and recovery suggestion.
        viewModel.handleEngineEvent(
            .reconfigurationFailed(
                reason: .outputDeviceDisconnected,
                error: .noDefaultOutputDevice
            )
        )
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.errorRecoverySuggestion != nil)
        #expect(!viewModel.shouldShowPermissionGuidance)
    }

    @Test("Asynchronous engine events propagate to PhaslitViewModel on MainActor")
    func asynchronousEngineEventsPropagateToViewModel() async throws {
        let store = SpatialParameterStore()
        let speakers = AudioOutputDevice(id: 1, uid: "Speakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 2, uid: "Headphones", name: "Headphones", sampleRate: 44_100)
        let music = AudioProcess(
            id: 55,
            pid: 5_500,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        let processListBox = LockedBox<[AudioProcess]>([music])
        let currentDeviceBox = LockedBox<AudioOutputDevice?>(speakers)
        let backend = MockAudioBackend(outputDevice: speakers)
        let monitorFactory = MockViewModelMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { currentDeviceBox.value }
        )

        let viewModel = PhaslitViewModel(
            engine: engine,
            parameterStore: store,
            processFetcher: { processListBox.value },
            observerStarter: { _ in {} }
        )

        viewModel.startObservingProcesses()
        viewModel.selectSource(.process(music))
        viewModel.start()
        #expect(viewModel.activeOutputDeviceName == "Speakers")
        #expect(monitorFactory.monitors.count == 1)

        // Emit output device switch from background monitor and wait for MainActor update.
        backend.outputDevice = headphones
        currentDeviceBox.value = headphones
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)

        for _ in 0..<50 where viewModel.activeOutputDeviceName != "Headphones" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.activeOutputDeviceName == "Headphones")
        #expect(viewModel.activeOutputSampleRateText == "44.1 kHz")
        #expect(viewModel.statusNotice?.contains("Headphones") == true)

        // Emit target process termination from new monitor and verify reset to stopped + systemAudio.
        processListBox.value = []
        monitorFactory.monitors[1].emit(.targetProcessTerminated(music))

        for _ in 0..<50 where viewModel.operationalStatus != .stopped {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.selectedSource == .systemAudio)
        #expect(viewModel.statusNotice?.contains("Music") == true)
    }

    @Test("HPF/LPF logarithmic sliders, frequency formatting, and filter reset behave accurately")
    func frequencyBandFilterControlsAndReset() {
        let store = SpatialParameterStore()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: store,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        #expect(viewModel.isFilterDefault)
        #expect(!viewModel.isFrequencyFilterActive)
        #expect(viewModel.frequencyFilterSummary == "OFF")
        #expect(viewModel.formattedHPFFrequency == "80 Hz")
        #expect(viewModel.formattedLPFFrequency == "12.0 kHz")

        // Logarithmic scale endpoints and decade ticks (20, 200, 2000, 20000 Hz -> 0, 1/3, 2/3, 1).
        #expect(abs(PhaslitViewModel.frequencyToNormalizedSlider(20.0) - 0.0) < 1e-6)
        #expect(abs(PhaslitViewModel.frequencyToNormalizedSlider(200.0) - (1.0 / 3.0)) < 1e-6)
        #expect(abs(PhaslitViewModel.frequencyToNormalizedSlider(2_000.0) - (2.0 / 3.0)) < 1e-6)
        #expect(abs(PhaslitViewModel.frequencyToNormalizedSlider(20_000.0) - 1.0) < 1e-6)

        #expect(abs(PhaslitViewModel.normalizedSliderToFrequency(0.0) - 20.0) < 1e-3)
        #expect(abs(PhaslitViewModel.normalizedSliderToFrequency(1.0 / 3.0) - 200.0) < 1e-2)
        #expect(abs(PhaslitViewModel.normalizedSliderToFrequency(2.0 / 3.0) - 2_000.0) < 1e-1)
        #expect(abs(PhaslitViewModel.normalizedSliderToFrequency(1.0) - 20_000.0) < 1.0)

        // Round-trip via ViewModel slider bindings automatically enables HPF/LPF when OFF.
        #expect(!viewModel.hpfEnabled)
        #expect(!viewModel.lpfEnabled)
        viewModel.hpfSliderValue = 0.5
        #expect(viewModel.hpfEnabled)
        #expect(!viewModel.lpfEnabled)
        #expect(store.tryLoadRealtime()?.hpfEnabled == true)
        #expect(abs(viewModel.hpfSliderValue - 0.5) < 1e-4)
        #expect(abs(Double(viewModel.hpfFrequencyHz) - 20.0 * sqrt(1_000.0)) < 1.0)
        #expect(!viewModel.isFilterDefault)

        viewModel.lpfSliderValue = 2.0 / 3.0
        #expect(viewModel.lpfEnabled)
        #expect(store.tryLoadRealtime()?.lpfEnabled == true)
        #expect(abs(viewModel.lpfFrequencyHz - 2_000.0) < 1.0)
        #expect(viewModel.formattedLPFFrequency == "2.0 kHz")

        // Non-finite and out-of-bounds slider inputs are clamped safely.
        #expect(PhaslitViewModel.frequencyToNormalizedSlider(.nan) == 0.0)
        #expect(PhaslitViewModel.frequencyToNormalizedSlider(100_000.0) == 1.0)
        #expect(PhaslitViewModel.normalizedSliderToFrequency(.nan) == SpatialParameters.frequencyRange.lowerBound)
        #expect(PhaslitViewModel.normalizedSliderToFrequency(-0.5) == SpatialParameters.frequencyRange.lowerBound)
        #expect(PhaslitViewModel.normalizedSliderToFrequency(1.5) == SpatialParameters.frequencyRange.upperBound)

        // Formatting covers Hz/kHz boundary cleanly.
        #expect(PhaslitViewModel.formatFrequency(20.0) == "20 Hz")
        #expect(PhaslitViewModel.formatFrequency(999.0) == "999 Hz")
        #expect(PhaslitViewModel.formatFrequency(999.6) == "1.0 kHz")
        #expect(PhaslitViewModel.formatFrequency(1_000.0) == "1.0 kHz")
        #expect(PhaslitViewModel.formatFrequency(20_000.0) == "20.0 kHz")
        #expect(PhaslitViewModel.formatFrequency(.nan) == "20 Hz")

        // Toggling filters updates store and summary; resetFilters restores OFF without auto-enabling.
        viewModel.lpfEnabled = false
        #expect(viewModel.isFrequencyFilterActive)
        #expect(viewModel.frequencyFilterSummary == "HPF \(viewModel.formattedHPFFrequency)")
        viewModel.lpfEnabled = true
        #expect(
            viewModel.frequencyFilterSummary
                == "HPF \(viewModel.formattedHPFFrequency) / LPF \(viewModel.formattedLPFFrequency)"
        )
        viewModel.hpfEnabled = false
        #expect(viewModel.isFrequencyFilterActive)
        #expect(viewModel.frequencyFilterSummary == "LPF \(viewModel.formattedLPFFrequency)")
        viewModel.hpfEnabled = true
        #expect(!viewModel.isFilterDefault)
        #expect(store.tryLoadRealtime()?.hpfEnabled == true)
        #expect(store.tryLoadRealtime()?.lpfEnabled == true)

        viewModel.resetFilters()
        #expect(viewModel.isFilterDefault)
        #expect(!viewModel.isFrequencyFilterActive)
        #expect(viewModel.frequencyFilterSummary == "OFF")
        #expect(!viewModel.hpfEnabled)
        #expect(!viewModel.lpfEnabled)
        #expect(viewModel.hpfFrequencyHz == SpatialParameters.defaultHPFFrequencyHz)
        #expect(viewModel.lpfFrequencyHz == SpatialParameters.defaultLPFFrequencyHz)
        #expect(store.tryLoadRealtime() == viewModel.parameters)

        // Applying a preset with disabled filters does not auto-enable HPF/LPF.
        #expect(viewModel.applyPreset(id: "builtin.vocal-isolate"))
        #expect(viewModel.hpfEnabled)
        #expect(!viewModel.lpfEnabled)
        #expect(viewModel.applyPreset(id: "builtin.flat"))
        #expect(!viewModel.hpfEnabled)
        #expect(!viewModel.lpfEnabled)

        // Restoring persisted settings with custom frequencies while disabled does not auto-enable HPF/LPF.
        let persistedStore = InMemorySettingsStore()
        persistedStore.save(
            PersistedAppSettings(
                parameters: SpatialParameters(
                    hpfEnabled: false,
                    hpfFrequencyHz: 320.0,
                    lpfEnabled: false,
                    lpfFrequencyHz: 4_000.0
                )
            )
        )
        let restoredViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: persistedStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restoredViewModel.shutdown() }
        #expect(!restoredViewModel.hpfEnabled)
        #expect(!restoredViewModel.lpfEnabled)
        #expect(abs(restoredViewModel.hpfFrequencyHz - 320.0) < 1e-3)
        #expect(abs(restoredViewModel.lpfFrequencyHz - 4_000.0) < 1e-3)
    }

    @Test("Spectrum rendering and consumer activity follow lifecycle, visualization mode, and window visibility")
    func spectrumRenderingLifecycleAndVisibilityControl() async throws {
        let store = SpatialParameterStore()
        let spectrumBuffer = SpatialSpectrumBuffer()
        let backend = MockAudioBackend()
        let monitorFactory = MockViewModelMonitorFactory()
        let engine = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 0,
            currentOutputDeviceProvider: { nil }
        )
        let viewModel = PhaslitViewModel(
            engine: engine,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        // Initially stopped and unattached -> inactive.
        #expect(viewModel.visualizationMode == .map2D)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        // Attaching the 2D view while stopped still keeps rendering inactive.
        viewModel.setVisualizationAttached(true)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        // Starting capture activates spectrum rendering and DSP analysis.
        viewModel.start()
        #expect(viewModel.isRunning)
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(spectrumBuffer.isConsumerActive)

        // Switching to 1D curve pauses 2D rendering & DSP spectrum analysis.
        viewModel.visualizationMode = .curve1D
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        // Switching back to 2D map resumes rendering & analysis.
        viewModel.visualizationMode = .map2D
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(spectrumBuffer.isConsumerActive)

        // Hiding/minimizing the window pauses rendering & analysis; restoring resumes.
        viewModel.setWindowVisible(false)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        viewModel.setWindowVisible(true)
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(spectrumBuffer.isConsumerActive)

        // Reconfiguring state disables active rendering until running again.
        viewModel.handleEngineEvent(
            .stateChanged(.reconfiguring(source: .systemAudio, reason: .defaultOutputDeviceChanged))
        )
        #expect(viewModel.isReconfiguring)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        backend.nextError = AudioCaptureError.outputDeviceUnavailable(name: "DAC")
        monitorFactory.monitors[0].emit(.defaultOutputDeviceChanged)
        for _ in 0..<50 where viewModel.isActive {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        // Restarting reactivates, and stop / shutdown turn it off cleanly.
        viewModel.start()
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(spectrumBuffer.isConsumerActive)

        viewModel.stop()
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)

        viewModel.start()
        #expect(viewModel.isSpectrumRenderingActive)
        viewModel.shutdown()
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!spectrumBuffer.isConsumerActive)
    }

    @Test("Persists parameters, source, visualization mode, and presets across app restarts")
    func persistenceRestoresStateAcrossRestart() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        let musicLaunch1 = AudioProcess(
            id: 10,
            pid: 1_000,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )

        let firstStore = SpatialParameterStore()
        let firstViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: firstStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [musicLaunch1] },
            observerStarter: { _ in {} }
        )

        firstViewModel.startObservingProcesses()
        firstViewModel.selectSource(.process(musicLaunch1))
        firstViewModel.visualizationMode = .curve1D
        firstViewModel.isMenuBarResidentEnabled = true
        firstViewModel.hideDockIconWhenWindowClosed = true
        firstViewModel.isFrequencyFilterExpanded = false
        firstViewModel.pan = -0.4
        firstViewModel.width = 0.55
        firstViewModel.depth = 0.8
        firstViewModel.mode = .cut
        firstViewModel.monoMonitor = true
        firstViewModel.hpfEnabled = true
        firstViewModel.hpfFrequencyHz = 160.0
        firstViewModel.lpfEnabled = true
        firstViewModel.lpfFrequencyHz = 6_500.0

        let savedPreset = try firstViewModel.saveCurrentAsPreset(name: "Practice Mix")
        #expect(firstViewModel.selectedPresetID == savedPreset.id)

        // Simulate app restart with a new PID / AudioObjectID for the same app bundle.
        let musicLaunch2 = AudioProcess(
            id: 99,
            pid: 9_999,
            bundleID: "com.apple.Music",
            name: "Music",
            isRunning: true,
            isRunningOutput: true
        )
        let restartedStore = SpatialParameterStore()
        let restartedViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: restartedStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [musicLaunch2] },
            observerStarter: { _ in {} }
        )

        // Parameters, visualization mode, user presets, and selected preset are restored immediately.
        #expect(restartedViewModel.parameters == firstViewModel.parameters)
        #expect(restartedStore.tryLoadRealtime() == firstViewModel.parameters)
        #expect(restartedViewModel.visualizationMode == .curve1D)
        #expect(restartedViewModel.isMenuBarResidentEnabled)
        #expect(restartedViewModel.hideDockIconWhenWindowClosed)
        #expect(!restartedViewModel.isFrequencyFilterExpanded)
        #expect(restartedViewModel.userPresets == [savedPreset])
        #expect(restartedViewModel.selectedPresetID == savedPreset.id)

        // Process selection is restored on initial process refresh by matching bundleID.
        restartedViewModel.startObservingProcesses()
        #expect(restartedViewModel.selectedSource == .process(musicLaunch2))

        // If the persisted process is no longer running on another restart, falls back to systemAudio cleanly.
        let fallbackViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        fallbackViewModel.startObservingProcesses()
        #expect(fallbackViewModel.selectedSource == .systemAudio)
    }

    @Test("Preset apply, save, rename, overwrite, and delete synchronize with DSP store and UI state")
    func presetLifecycleAndDSPIntegration() throws {
        let settingsStore = InMemorySettingsStore()
        let parameterStore = SpatialParameterStore()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: parameterStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        // Enable bypass before applying a preset to confirm bypass is preserved while audio params update.
        viewModel.bypass = true
        let vocalIsolate = try #require(viewModel.builtInPresets.first { $0.name == "Vocal Isolate" })
        #expect(viewModel.applyPreset(id: vocalIsolate.id))
        #expect(viewModel.selectedPresetID == vocalIsolate.id)
        #expect(!viewModel.canModifySelectedPreset)
        #expect(viewModel.bypass)
        #expect(viewModel.parameters.matchesAudioSettings(of: vocalIsolate.parameters))
        #expect(parameterStore.tryLoadRealtime() == viewModel.parameters)

        // Toggling bypass keeps the active preset selected.
        viewModel.toggleBypass()
        #expect(!viewModel.bypass)
        #expect(viewModel.selectedPresetID == vocalIsolate.id)
        #expect(parameterStore.tryLoadRealtime()?.bypass == false)

        // Manual parameter edit transitions selection back to custom (nil).
        viewModel.pan = 0.72
        #expect(viewModel.selectedPresetID == nil)

        // Save current parameters as a user preset, rename it, overwrite it, and re-apply it.
        let custom = try viewModel.saveCurrentAsPreset(name: "Right Lead")
        #expect(viewModel.selectedPresetID == custom.id)
        #expect(viewModel.canModifySelectedPreset)
        #expect(viewModel.userPresets.count == 1)

        let renamed = try viewModel.renameUserPreset(id: custom.id, to: "Right Lead Tight")
        #expect(renamed.name == "Right Lead Tight")
        #expect(viewModel.selectedPreset?.name == "Right Lead Tight")

        // Switch to Flat built-in preset and verify DSP store reflects depth == 0.0.
        let flat = try #require(viewModel.builtInPresets.first { $0.name == "Flat" })
        #expect(viewModel.applyPreset(id: flat.id))
        #expect(viewModel.depth == 0.0)
        #expect(parameterStore.tryLoadRealtime()?.depth == 0.0)

        // Re-apply user preset and verify real-time DSP store restores saved pan immediately.
        #expect(viewModel.applyPreset(id: custom.id))
        #expect(viewModel.pan == 0.72)
        #expect(parameterStore.tryLoadRealtime()?.pan == 0.72)

        // Overwrite user preset with modified width.
        viewModel.width = 0.22
        #expect(viewModel.selectedPresetID == nil)
        let overwritten = try viewModel.overwriteUserPreset(id: custom.id)
        #expect(overwritten.parameters.width == 0.22)
        #expect(viewModel.selectedPresetID == custom.id)

        // Deleting the selected user preset clears selectedPresetID while keeping current DSP parameters.
        try viewModel.deleteUserPreset(id: custom.id)
        #expect(viewModel.userPresets.isEmpty)
        #expect(viewModel.selectedPresetID == nil)
        #expect(viewModel.width == 0.22)
        #expect(parameterStore.tryLoadRealtime()?.width == 0.22)

        // Applying an unknown preset ID returns false without mutating state.
        #expect(!viewModel.applyPreset(id: "unknown.preset"))
    }

    @Test("Convenience initializer restores persisted parameters and falls back safely on corrupted UserDefaults")
    func convenienceInitRestoresAndRecoversFromCorruption() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        let saved = PersistedAppSettings(
            parameters: SpatialParameters(
                pan: 0.35,
                width: 0.5,
                mode: .cut,
                depth: 0.75,
                monoMonitor: true,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 200.0
            ),
            visualizationMode: .curve1D
        )
        settingsStore.save(saved)

        let restored = PhaslitViewModel(settingsStore: settingsStore)
        #expect(restored.parameters == saved.parameters)
        #expect(restored.parameterStore.tryLoadRealtime() == saved.parameters)
        #expect(restored.visualizationMode == .curve1D)

        // Corrupted payload falls back cleanly to default parameters without crashing.
        defaults.set(Data("corrupted-bytes".utf8), forKey: UserDefaultsSettingsStore.defaultStorageKey)
        let recovered = PhaslitViewModel(settingsStore: settingsStore)
        #expect(recovered.parameters == SpatialParameters())
        #expect(recovered.parameterStore.tryLoadRealtime() == SpatialParameters())
        #expect(recovered.visualizationMode == .map2D)
    }

    @Test("Input mode switching persists, tears down live capture, and hides permission guidance in file mode")
    func inputModeSwitchingAndPermissionGuidance() {
        let liveBackend = MockAudioBackend()
        let fileBackend = MockViewModelFileBackend()
        let settingsStore = InMemorySettingsStore()
        let permissionChecker = MockPermissionChecker(status: .denied)
        let store = SpatialParameterStore()

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            permissionChecker: permissionChecker
        )

        #expect(viewModel.inputMode == .liveCapture)
        #expect(viewModel.shouldShowPermissionGuidance)

        viewModel.start()
        #expect(viewModel.isRunning)
        #expect(liveBackend.createdSessions.count == 1)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)

        // Switching to file mode tears down live capture, persists mode, and hides permission banner.
        viewModel.selectInputMode(.filePlayback)
        #expect(viewModel.inputMode == .filePlayback)
        #expect(!viewModel.shouldShowPermissionGuidance)
        #expect(liveBackend.createdSessions[0].teardownCount == 1)
        #expect(settingsStore.load().inputMode == .filePlayback)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.menuBarSourceSummary == "No File Selected")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.menuBarSourceSummary == "ファイル未選択")
        }

        // Switching back to live capture restores permission guidance if still denied.
        permissionChecker.status = .denied
        viewModel.refreshPermissionStatus()
        viewModel.selectInputMode(.liveCapture)
        #expect(viewModel.inputMode == .liveCapture)
        #expect(viewModel.shouldShowPermissionGuidance)
        #expect(settingsStore.load().inputMode == .liveCapture)
    }

    @Test("File playback lifecycle updates operational status, spectrum rendering, timer, and scrubbing")
    func filePlaybackLifecycleAndScrubbing() {
        let liveBackend = MockAudioBackend()
        let fileBackend = MockViewModelFileBackend()
        let spectrumBuffer = SpatialSpectrumBuffer()
        let store = SpatialParameterStore()

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: store,
            spectrumBuffer: spectrumBuffer,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        viewModel.setVisualizationAttached(true)

        // Load a file while in live mode -> automatically switches to file playback.
        let url = URL(fileURLWithPath: "/tmp/demo.wav")
        viewModel.loadAudioFile(at: url)
        #expect(viewModel.inputMode == .filePlayback)
        #expect(viewModel.loadedAudioFile?.fileName == "demo.wav")
        #expect(viewModel.playbackDuration == 120)
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.menuBarSourceSummary == "demo.wav")
        #expect(!viewModel.isPlaybackPositionTimerActive)

        // Play starts position polling, activates spectrum consumer, and reports output device.
        viewModel.playFile()
        #expect(viewModel.filePlaybackState.isPlaying)
        #expect(viewModel.isRunning)
        #expect(viewModel.isActive)
        #expect(viewModel.operationalStatus == .active)
        #expect(viewModel.isSpectrumRenderingActive)
        #expect(spectrumBuffer.isConsumerActive)
        #expect(viewModel.isPlaybackPositionTimerActive)
        #expect(viewModel.activeOutputDeviceName == "Studio Monitor")
        #expect(viewModel.activeOutputSampleRateText == "48 kHz")

        // Polling updates current time while playing, but does not fight user scrubbing.
        fileBackend.setPosition(15.0)
        viewModel.pollPlaybackPosition()
        #expect(viewModel.playbackCurrentTime == 15.0)

        viewModel.beginSeeking()
        #expect(viewModel.isSeeking)
        viewModel.updateSeekingPreview(42.5)
        #expect(viewModel.playbackCurrentTime == 42.5)
        fileBackend.setPosition(16.0)
        viewModel.pollPlaybackPosition()
        #expect(viewModel.playbackCurrentTime == 42.5)

        viewModel.endSeeking(at: 42.5)
        #expect(!viewModel.isSeeking)
        #expect(fileBackend.seekTargets == [42.5])
        #expect(viewModel.playbackCurrentTime == 42.5)

        // Bypass while playing switches status to bypassed.
        viewModel.toggleBypass()
        #expect(viewModel.operationalStatus == .bypassed)
        viewModel.toggleBypass()
        #expect(viewModel.operationalStatus == .active)

        // Pause transitions to paused status and invalidates the position timer.
        viewModel.toggleFilePlayback()
        #expect(viewModel.filePlaybackState.isPaused)
        #expect(viewModel.operationalStatus == .paused)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.operationalStatus.label == "Paused")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.operationalStatus.label == "一時停止")
        }
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .paused))
        #expect(!viewModel.isRunning)
        #expect(!viewModel.isSpectrumRenderingActive)
        #expect(!viewModel.isPlaybackPositionTimerActive)

        // Resume and stop rewind position and keep file loaded.
        viewModel.toggleFilePlayback()
        #expect(viewModel.filePlaybackState.isPlaying)
        #expect(viewModel.isPlaybackPositionTimerActive)

        viewModel.stopFile()
        #expect(viewModel.operationalStatus == .stopped)
        #expect(viewModel.playbackCurrentTime == 0)
        #expect(viewModel.loadedAudioFile != nil)
        #expect(!viewModel.isPlaybackPositionTimerActive)

        // Asynchronous playback error and device reconfiguration events surface notices/errors.
        let device = AudioOutputDevice(id: 99, uid: "DAC", name: "USB DAC", sampleRate: 96_000)
        viewModel.handleFileEvent(.outputDeviceReconfigured(outputDevice: device))
        #expect(viewModel.statusNotice?.contains("USB DAC") == true)

        viewModel.handleFileEvent(.playbackError(.playbackStartFailed(description: "device busy")))
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.errorRecoverySuggestion != nil)

        // Shutdown stops timer, clears handlers, and unloads file.
        viewModel.playFile()
        #expect(viewModel.isPlaybackPositionTimerActive)
        viewModel.shutdown()
        #expect(!viewModel.isPlaybackPositionTimerActive)
        #expect(viewModel.filePlaybackState == .idle)
        #expect(viewModel.loadedAudioFile == nil)
        #expect(viewModel.playbackCurrentTime == 0)
        #expect(fileBackend.unloadCount == 1)
    }

    @Test("Playback time and file summary formatting helpers handle edge cases")
    func playbackFormattingHelpers() {
        #expect(PhaslitViewModel.formatPlaybackTime(-5) == "0:00")
        #expect(PhaslitViewModel.formatPlaybackTime(.nan) == "0:00")
        #expect(PhaslitViewModel.formatPlaybackTime(0) == "0:00")
        #expect(PhaslitViewModel.formatPlaybackTime(9.9) == "0:09")
        #expect(PhaslitViewModel.formatPlaybackTime(65) == "1:05")
        #expect(PhaslitViewModel.formatPlaybackTime(3_661) == "1:01:01")

        let mono = AudioFileMetadata(
            url: URL(fileURLWithPath: "/tmp/voice.wav"),
            fileName: "voice.wav",
            duration: 10,
            sampleRate: 44_100,
            channelCount: 1,
            frameCount: 441_000,
            formatLabel: "WAV"
        )
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitViewModel.formatFileSummary(mono) == "WAV · 44.1 kHz · Mono → Stereo")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitViewModel.formatFileSummary(mono) == "WAV・44.1 kHz・モノラル→ステレオ")
        }

        let stereo = AudioFileMetadata(
            url: URL(fileURLWithPath: "/tmp/mix.flac"),
            fileName: "mix.flac",
            duration: 10,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 480_000,
            formatLabel: "FLAC"
        )
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitViewModel.formatFileSummary(stereo) == "FLAC · 48 kHz · Stereo")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitViewModel.formatFileSummary(stereo) == "FLAC・48 kHz・ステレオ")
        }

        #expect(PhaslitViewModel.formatPlaybackRate(1.0) == "1.00x")
        #expect(PhaslitViewModel.formatPlaybackRate(0.75) == "0.75x")
        #expect(PhaslitViewModel.formatPlaybackRate(0.1) == "0.50x")
        #expect(PhaslitViewModel.formatPlaybackRate(3.0) == "1.50x")
        #expect(PhaslitViewModel.formatPlaybackRate(.nan) == "1.00x")

        #expect(PhaslitViewModel.formatPrecisePlaybackTime(-1) == "0:00.0")
        #expect(PhaslitViewModel.formatPrecisePlaybackTime(.nan) == "0:00.0")
        #expect(PhaslitViewModel.formatPrecisePlaybackTime(12.34) == "0:12.3")
        #expect(PhaslitViewModel.formatPrecisePlaybackTime(65.96) == "1:06.0")
        #expect(PhaslitViewModel.formatPrecisePlaybackTime(3_661.5) == "1:01:01.5")
    }

    @Test("Playback speed controls clamp, step, reset, and synchronize with the file engine")
    func playbackSpeedControls() {
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        #expect(viewModel.playbackRate == 1.0)
        #expect(viewModel.isPlaybackRateDefault)
        #expect(viewModel.formattedPlaybackRate == "1.00x")

        viewModel.setPlaybackRate(0.2)
        #expect(viewModel.playbackRate == AudioFilePlaybackSpeed.minRate)
        #expect(!viewModel.isPlaybackRateDefault)

        viewModel.setPlaybackRate(2.5)
        #expect(viewModel.playbackRate == AudioFilePlaybackSpeed.maxRate)

        viewModel.setPlaybackRate(.nan)
        #expect(viewModel.playbackRate == AudioFilePlaybackSpeed.defaultRate)

        viewModel.stepPlaybackRate(by: -AudioFilePlaybackSpeed.step)
        #expect(abs(viewModel.playbackRate - 0.95) < 1e-6)
        viewModel.stepPlaybackRate(by: -AudioFilePlaybackSpeed.step)
        #expect(abs(viewModel.playbackRate - 0.90) < 1e-6)
        viewModel.resetPlaybackRate()
        #expect(viewModel.playbackRate == 1.0)
        #expect(viewModel.isPlaybackRateDefault)
        #expect(fileBackend.recordedRates.last == 1.0)
    }

    @Test("File pitch transpose controls clamp, step, reset, update latency, and stay session-scoped")
    func filePitchTransposeControlsAndLatencyTracking() throws {
        let settingsStore = InMemorySettingsStore()
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        #expect(!viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == .zero)
        #expect(viewModel.filePitchTransposeSemitones == 0)
        #expect(viewModel.isFilePitchTransposeDefault)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedFilePitchTranspose == "0 st")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.formattedFilePitchTranspose == "0 半音")
        }

        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/transpose.wav"))
        viewModel.playFile()

        // At 1.0x and transpose disabled, TimePitch is bypassed.
        if case .filePlayback(let metrics) = try #require(viewModel.latencyMetrics) {
            #expect(!metrics.isTimePitchActive)
            #expect(metrics.timePitchLatencySeconds == 0.0)
        } else {
            Issue.record("Expected file playback latency metrics")
        }
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("off") == true)
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.latencyBreakdownText?.contains("オフ") == true)
        }

        // Clamps out-of-range values, auto-enables transpose, and activates TimePitch even at 1.0x speed.
        viewModel.setFilePitchTranspose(semitones: -20)
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: -12))
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedFilePitchTranspose == "-12 st")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.formattedFilePitchTranspose == "-12 半音")
        }
        #expect(!viewModel.isFilePitchTransposeDefault)
        #expect(viewModel.playbackRate == 1.0)
        if case .filePlayback(let metrics) = try #require(viewModel.latencyMetrics) {
            #expect(metrics.isTimePitchActive)
            #expect(metrics.timePitchLatencySeconds > 0.0)
        } else {
            Issue.record("Expected active TimePitch latency metrics when transposed")
        }
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("off") == false)
        }

        viewModel.setFilePitchTranspose(semitones: 20)
        #expect(viewModel.filePitchTransposeSemitones == 12)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedFilePitchTranspose == "+12 st")
        }

        viewModel.stepFilePitchTranspose(by: -1)
        #expect(viewModel.filePitchTransposeSemitones == 11)
        viewModel.filePitchTransposeSemitones = -2
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: -2))
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedFilePitchTranspose == "-2 st")
        }

        // Resetting transpose sets semitones to 0 while keeping ON state and active TimePitch.
        viewModel.resetFilePitchTranspose()
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == .zero)
        #expect(viewModel.isFilePitchTransposeDefault)
        #expect(fileBackend.recordedTransposes.last == .zero)
        if case .filePlayback(let metrics) = try #require(viewModel.latencyMetrics) {
            #expect(metrics.isTimePitchActive)
            #expect(metrics.timePitchLatencySeconds > 0.0)
        } else {
            Issue.record("Expected TimePitch to remain active at 0 semitones while enabled")
        }
        try PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("off") == false)
            let activeZeroPresentation = try #require(viewModel.latencyPresentation)
            #expect(activeZeroPresentation.primaryRows[1].label == "Speed & Key")
            #expect(!activeZeroPresentation.primaryRows[1].isSecondary)
        }
        try PhaslitL10n.withLanguage(.ja) {
            let activeZeroPresentation = try #require(viewModel.latencyPresentation)
            #expect(activeZeroPresentation.primaryRows[1].label == "速度・キー変更")
        }

        // Disabling preserves semitones and bypasses TimePitch at 1.0x; re-enabling restores preserved semitones.
        viewModel.setFilePitchTranspose(semitones: 3)
        viewModel.setFilePitchTransposeEnabled(false)
        #expect(!viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: 3))
        if case .filePlayback(let metrics) = try #require(viewModel.latencyMetrics) {
            #expect(!metrics.isTimePitchActive)
            #expect(metrics.timePitchLatencySeconds == 0.0)
        } else {
            Issue.record("Expected bypassed TimePitch latency metrics when disabled")
        }
        try PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("off") == true)
            let disabledPresentation = try #require(viewModel.latencyPresentation)
            #expect(disabledPresentation.primaryRows[1].label == "Speed & Key (Off)")
            #expect(disabledPresentation.primaryRows[1].value == "0.0 ms")
            #expect(disabledPresentation.primaryRows[1].isSecondary)
        }
        try PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.latencyBreakdownText?.contains("オフ") == true)
            let disabledPresentation = try #require(viewModel.latencyPresentation)
            #expect(disabledPresentation.primaryRows[1].label == "速度・キー変更（オフ）")
        }

        viewModel.setFilePitchTransposeEnabled(true)
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: 3))
        viewModel.setFilePitchTransposeEnabled(false)

        // Resetting while OFF resets semitones to 0 and keeps OFF.
        viewModel.resetFilePitchTranspose()
        #expect(!viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == .zero)

        // Setting non-zero transpose is session-scoped and not persisted into PersistedAppSettings.
        viewModel.setFilePitchTranspose(semitones: 3)
        let restarted = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: MockViewModelFileBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restarted.shutdown() }
        #expect(!restarted.isFilePitchTransposeEnabled)
        #expect(restarted.filePitchTranspose == .zero)
    }

    @Test("Live pitch transpose updates latency, stays independent from file mode, and survives reinitialization")
    func livePitchTransposeControlsIndependenceAndReconfiguration() async throws {
        let settingsStore = InMemorySettingsStore()
        let speakers = AudioOutputDevice(id: 77, uid: "Speakers", name: "Speakers", sampleRate: 48_000)
        let headphones = AudioOutputDevice(id: 88, uid: "Headphones", name: "Headphones", sampleRate: 44_100)
        let liveBackend = MockAudioBackend(outputDevice: speakers)
        let fileBackend = MockViewModelFileBackend()
        let monitorFactory = MockViewModelMonitorFactory()
        let observedDevice = LockedBox<AudioOutputDevice?>(speakers)

        let engine = ProcessTapAudioEngine(
            backend: liveBackend,
            monitorFactory: monitorFactory,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 1,
            currentOutputDeviceProvider: { observedDevice.value }
        )
        let viewModel = PhaslitViewModel(
            engine: engine,
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        #expect(!viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == .zero)
        #expect(viewModel.livePitchTransposeSemitones == 0)
        #expect(viewModel.isLivePitchTransposeDefault)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedLivePitchTranspose == "0 st")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.formattedLivePitchTranspose == "0 半音")
        }

        viewModel.start()
        let baselineMetrics = try #require(viewModel.latencyMetrics)
        if case .liveCapture(let live) = baselineMetrics {
            #expect(!live.isPitchShiftActive)
            #expect(live.pitchShiftLatencySeconds == 0.0)
        } else {
            Issue.record("Expected live capture latency metrics")
        }
        #expect(viewModel.compactLatencyText == "+66 ms")
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("Key shift (off): 0.0 ms") == true)
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.latencyBreakdownText?.contains("キー変更（オフ）: 0.0 ms") == true)
        }

        // Clamps out-of-range values, auto-enables transpose, and reflects pitch-shift lookahead delay immediately.
        viewModel.setLivePitchTranspose(semitones: -20)
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -12))
        #expect(viewModel.livePitchTransposeSemitones == -12)
        #expect(!viewModel.isLivePitchTransposeDefault)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedLivePitchTranspose == "-12 st")
        }
        if case .liveCapture(let live) = try #require(viewModel.latencyMetrics) {
            #expect(live.isPitchShiftActive)
            #expect(abs(live.pitchShiftLatencySeconds - (4096.0 / 48_000.0)) < 1e-6)
            #expect(
                abs(live.totalAddedLatencySeconds - (baselineMetrics.primaryLatencySeconds + 4096.0 / 48_000.0)) < 1e-6
            )
        } else {
            Issue.record("Expected active pitch-shift live capture latency metrics")
        }
        #expect(viewModel.compactLatencyText == "+151 ms")
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("Key shift: 85.3 ms") == true)
            #expect(viewModel.latencyBreakdownText?.contains("off") == false)
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.latencyBreakdownText?.contains("キー変更: 85.3 ms") == true)
            #expect(viewModel.latencyBreakdownText?.contains("オフ") == false)
        }

        // Stepping, direct property setter, and clamping at +12.
        viewModel.setLivePitchTranspose(semitones: 20)
        #expect(viewModel.livePitchTransposeSemitones == 12)
        viewModel.stepLivePitchTranspose(by: -1)
        #expect(viewModel.livePitchTransposeSemitones == 11)
        viewModel.livePitchTransposeSemitones = -3
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -3))
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedLivePitchTranspose == "-3 st")
        }

        // File playback transpose enabled/value remain completely independent across mode switches.
        #expect(!viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == .zero)
        viewModel.selectInputMode(.filePlayback)
        viewModel.setFilePitchTranspose(semitones: 5)
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: 5))
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -3))

        viewModel.selectInputMode(.liveCapture)
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -3))
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: 5))

        // Restart live capture and verify automatic output device switch preserves live transpose and updates latency.
        viewModel.start()
        liveBackend.outputDevice = headphones
        observedDevice.value = headphones
        let activeMonitor = try #require(monitorFactory.monitors.last)
        activeMonitor.emit(.defaultOutputDeviceChanged)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if viewModel.activeOutputDevice == headphones && !viewModel.isReconfiguring {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.activeOutputDevice == headphones)
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -3))
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedLivePitchTranspose == "-3 st")
        }
        if case .liveCapture(let reconfiguredMetrics) = try #require(viewModel.latencyMetrics) {
            #expect(reconfiguredMetrics.isPitchShiftActive)
            #expect(abs(reconfiguredMetrics.pitchShiftLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)
        } else {
            Issue.record("Expected reconfigured live capture latency metrics")
        }

        // Switching FFT preset preserves live transpose enabled state and value.
        viewModel.selectFFTPreset(.lowLatency)
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -3))

        // Resetting sets semitones to 0 while keeping ON state and active pitch-shift latency.
        viewModel.resetLivePitchTranspose()
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == .zero)
        #expect(viewModel.isLivePitchTransposeDefault)
        if case .liveCapture(let resetMetrics) = try #require(viewModel.latencyMetrics) {
            #expect(resetMetrics.isPitchShiftActive)
            #expect(abs(resetMetrics.pitchShiftLatencySeconds - (4096.0 / 44_100.0)) < 1e-6)
        } else {
            Issue.record("Expected pitch-shift stage to remain active at 0 semitones while enabled")
        }
        try PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("off") == false)
            let activeZeroLivePresentation = try #require(viewModel.latencyPresentation)
            #expect(activeZeroLivePresentation.primaryRows[1].label == "Key Shift")
            #expect(!activeZeroLivePresentation.primaryRows[1].isSecondary)
        }
        try PhaslitL10n.withLanguage(.ja) {
            let activeZeroLivePresentation = try #require(viewModel.latencyPresentation)
            #expect(activeZeroLivePresentation.primaryRows[1].label == "キー変更")
        }

        // Disabling preserves semitones and restores bypass state; re-enabling restores preserved semitones.
        viewModel.setLivePitchTranspose(semitones: -4)
        viewModel.setLivePitchTransposeEnabled(false)
        #expect(!viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -4))
        if case .liveCapture(let disabledMetrics) = try #require(viewModel.latencyMetrics) {
            #expect(!disabledMetrics.isPitchShiftActive)
            #expect(disabledMetrics.pitchShiftLatencySeconds == 0.0)
        } else {
            Issue.record("Expected bypassed pitch-shift latency metrics after disabling")
        }
        try PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.latencyBreakdownText?.contains("Key shift (off): 0.0 ms") == true)
            let disabledLivePresentation = try #require(viewModel.latencyPresentation)
            #expect(disabledLivePresentation.primaryRows[1].label == "Key Shift (Off)")
            #expect(disabledLivePresentation.primaryRows[1].value == "0.0 ms")
            #expect(disabledLivePresentation.primaryRows[1].isSecondary)
        }
        try PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.latencyBreakdownText?.contains("キー変更（オフ）: 0.0 ms") == true)
            let disabledLivePresentation = try #require(viewModel.latencyPresentation)
            #expect(disabledLivePresentation.primaryRows[1].label == "キー変更（オフ）")
        }

        viewModel.setLivePitchTransposeEnabled(true)
        #expect(viewModel.isLivePitchTransposeEnabled)
        #expect(viewModel.livePitchTranspose == PitchTranspose(semitones: -4))
        viewModel.setLivePitchTransposeEnabled(false)
        #expect(viewModel.isFilePitchTransposeEnabled)
        #expect(viewModel.filePitchTranspose == PitchTranspose(semitones: 5))

        // Live transpose is session-scoped and not persisted into PersistedAppSettings.
        viewModel.setLivePitchTranspose(semitones: -2)
        let restarted = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: MockViewModelFileBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restarted.shutdown() }
        #expect(!restarted.isLivePitchTransposeEnabled)
        #expect(restarted.livePitchTranspose == .zero)
    }

    @Test("A-B loop controls manage points, validation errors, nudging, toggle, jump, clear, and reload reset")
    func abLoopViewModelControls() {
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )

        // Safe no-op before any file is loaded.
        viewModel.setLoopPointA()
        viewModel.setLoopPointB()
        viewModel.toggleLoopEnabled()
        #expect(viewModel.loopPointA == nil)
        #expect(viewModel.loopPointB == nil)
        #expect(!viewModel.isLoopEnabled)

        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/practice.wav"))
        viewModel.seekFile(to: 10.0)
        viewModel.setLoopPointA()
        #expect(viewModel.loopPointA == 10.0)
        #expect(viewModel.loopPointB == nil)
        #expect(!viewModel.isLoopEnabled)
        #expect(!viewModel.canToggleLoop)
        #expect(fileBackend.loopRange == nil)

        // Setting B <= A surfaces localized error and leaves existing point A intact.
        viewModel.seekFile(to: 5.0)
        viewModel.setLoopPointB()
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.errorRecoverySuggestion != nil)
        #expect(viewModel.loopPointA == 10.0)
        #expect(viewModel.loopPointB == nil)
        #expect(!viewModel.isLoopEnabled)

        // Setting valid B > A clears error, enables loop automatically, and pushes range to backend.
        viewModel.seekFile(to: 25.0)
        viewModel.setLoopPointB()
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.loopPointB == 25.0)
        #expect(viewModel.isLoopEnabled)
        #expect(viewModel.canToggleLoop)
        #expect(viewModel.activeLoopRange?.start == 10.0)
        #expect(viewModel.activeLoopRange?.end == 25.0)
        #expect(fileBackend.loopRange?.start == 10.0)
        #expect(fileBackend.loopRange?.end == 25.0)

        // Nudging A/B updates both state and active backend loop range.
        viewModel.nudgeLoopPointA(by: 0.5)
        viewModel.nudgeLoopPointB(by: -0.5)
        #expect(abs((viewModel.loopPointA ?? 0) - 10.5) < 1e-6)
        #expect(abs((viewModel.loopPointB ?? 0) - 24.5) < 1e-6)
        #expect(abs((fileBackend.loopRange?.start ?? 0) - 10.5) < 1e-6)
        #expect(abs((fileBackend.loopRange?.end ?? 0) - 24.5) < 1e-6)

        // Toggling loop OFF keeps endpoints while disabling backend looping, then ON restores it.
        viewModel.toggleLoopEnabled()
        #expect(!viewModel.isLoopEnabled)
        #expect(viewModel.loopPointA != nil)
        #expect(viewModel.loopPointB != nil)
        #expect(fileBackend.loopRange == nil)

        viewModel.toggleLoopEnabled()
        #expect(viewModel.isLoopEnabled)
        #expect(fileBackend.loopRange != nil)

        // Jumping to point A seeks the engine to A.
        viewModel.jumpToLoopPointA()
        #expect(abs((fileBackend.seekTargets.last ?? 0) - 10.5) < 1e-6)

        // returnToStart() seeks to point A when A-B loop is enabled and preserves play/pause state.
        viewModel.playFile()
        viewModel.seekFile(to: 20.0)
        viewModel.returnToStart()
        #expect(abs((fileBackend.seekTargets.last ?? 0) - 10.5) < 1e-6)
        #expect(viewModel.filePlaybackState.isPlaying)

        // With A-B loop disabled, returnToStart() seeks to 0 while preserving paused state.
        viewModel.toggleLoopEnabled()
        viewModel.pauseFile()
        viewModel.seekFile(to: 18.0)
        viewModel.returnToStart()
        #expect(abs((fileBackend.seekTargets.last ?? 0) - 0.0) < 1e-6)
        #expect(viewModel.filePlaybackState.isPaused)

        // Clearing removes endpoints and disables backend loop.
        viewModel.clearLoopPoints()
        #expect(viewModel.loopPointA == nil)
        #expect(viewModel.loopPointB == nil)
        #expect(!viewModel.isLoopEnabled)
        #expect(fileBackend.loopRange == nil)

        // Reloading a new file clears loop points automatically.
        viewModel.setLoopPointA(at: 2.0)
        viewModel.setLoopPointB(at: 8.0)
        #expect(viewModel.isLoopEnabled)
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/next.wav"))
        #expect(viewModel.loopPointA == nil)
        #expect(viewModel.loopPointB == nil)
        #expect(!viewModel.isLoopEnabled)
        #expect(fileBackend.loopRange == nil)
    }

    @Test("Latency formatting helpers render compact labels and breakdowns for both playback modes")
    func latencyFormattingHelpers() {
        let liveMeasured = AudioLatencyMetrics.liveCapture(
            LiveCaptureLatencyMetrics(
                dspLatencySeconds: 2048.0 / 48_000.0,
                audioIOBufferLatencySeconds: 1096.0 / 48_000.0,
                outputDeviceLatencySeconds: 494.0 / 48_000.0,
                sampleRate: 48_000.0,
                fftSize: 2048,
                ioBufferFrameSize: 512,
                isMeasured: true
            )
        )
        #expect(PhaslitViewModel.formatCompactLatency(liveMeasured) == "+66 ms")
        PhaslitL10n.withLanguage(.en) {
            let liveBreakdown = PhaslitViewModel.formatLatencyBreakdown(liveMeasured)
            #expect(liveBreakdown.contains("Estimated added latency: +65.5 ms"))
            #expect(liveBreakdown.contains("Separation (FFT 2048): 42.7 ms"))
            #expect(liveBreakdown.contains("Key shift (off): 0.0 ms"))
            #expect(liveBreakdown.contains("I/O buffer (Measured, 512 frames): 22.8 ms"))
            #expect(liveBreakdown.contains("Output device latency (ref): 10.3 ms"))
        }
        PhaslitL10n.withLanguage(.ja) {
            let liveBreakdown = PhaslitViewModel.formatLatencyBreakdown(liveMeasured)
            #expect(liveBreakdown.contains("推定追加遅延: +65.5 ms"))
            #expect(liveBreakdown.contains("音声分離処理 (FFT 2048): 42.7 ms"))
            #expect(liveBreakdown.contains("キー変更（オフ）: 0.0 ms"))
            #expect(liveBreakdown.contains("I/O バッファ（実測・512 frames）: 22.8 ms"))
            #expect(liveBreakdown.contains("出力デバイス遅延（参考）: 10.3 ms"))
        }

        let liveTransposed = AudioLatencyMetrics.liveCapture(
            LiveCaptureLatencyMetrics(
                dspLatencySeconds: 2048.0 / 48_000.0,
                audioIOBufferLatencySeconds: 1096.0 / 48_000.0,
                outputDeviceLatencySeconds: 494.0 / 48_000.0,
                sampleRate: 48_000.0,
                fftSize: 2048,
                ioBufferFrameSize: 512,
                isMeasured: true,
                pitchShiftLatencySeconds: 4096.0 / 48_000.0,
                isPitchShiftActive: true
            )
        )
        #expect(PhaslitViewModel.formatCompactLatency(liveTransposed) == "+151 ms")
        PhaslitL10n.withLanguage(.en) {
            let liveTransposedBreakdown = PhaslitViewModel.formatLatencyBreakdown(liveTransposed)
            #expect(liveTransposedBreakdown.contains("Estimated added latency: +150.8 ms"))
            #expect(liveTransposedBreakdown.contains("Key shift: 85.3 ms"))
            #expect(!liveTransposedBreakdown.contains("off"))
        }
        PhaslitL10n.withLanguage(.ja) {
            let liveTransposedBreakdown = PhaslitViewModel.formatLatencyBreakdown(liveTransposed)
            #expect(liveTransposedBreakdown.contains("推定追加遅延: +150.8 ms"))
            #expect(liveTransposedBreakdown.contains("キー変更: 85.3 ms"))
            #expect(!liveTransposedBreakdown.contains("オフ"))
        }

        let liveEstimated = AudioLatencyMetrics.liveCapture(
            LiveCaptureLatencyMetrics(
                dspLatencySeconds: 1024.0 / 48_000.0,
                audioIOBufferLatencySeconds: 1096.0 / 48_000.0,
                outputDeviceLatencySeconds: 494.0 / 48_000.0,
                sampleRate: 48_000.0,
                fftSize: 1024,
                ioBufferFrameSize: 512,
                isMeasured: false
            )
        )
        #expect(PhaslitViewModel.formatCompactLatency(liveEstimated) == "+44 ms")
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitViewModel.formatLatencyBreakdown(liveEstimated).contains("Estimated, 512 frames"))
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitViewModel.formatLatencyBreakdown(liveEstimated).contains("推定・512 frames"))
        }

        let fileBypassed = AudioLatencyMetrics.filePlayback(
            FilePlaybackLatencyMetrics(
                dspLatencySeconds: 2048.0 / 48_000.0,
                timePitchLatencySeconds: 0.0,
                outputPresentationLatencySeconds: 0.001_437_5,
                sampleRate: 48_000.0,
                fftSize: 2048,
                isTimePitchActive: false
            )
        )
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitViewModel.formatCompactLatency(fileBypassed) == "Out 44 ms")
            let fileBypassedBreakdown = PhaslitViewModel.formatLatencyBreakdown(fileBypassed)
            #expect(fileBypassedBreakdown.contains("Separation (FFT 2048): 42.7 ms"))
            #expect(fileBypassedBreakdown.contains("Speed & Key (off): 0.0 ms"))
            #expect(fileBypassedBreakdown.contains("OS output delay: 1.4 ms"))
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitViewModel.formatCompactLatency(fileBypassed) == "出力遅延 44 ms")
            let fileBypassedBreakdown = PhaslitViewModel.formatLatencyBreakdown(fileBypassed)
            #expect(fileBypassedBreakdown.contains("音声分離処理 (FFT 2048): 42.7 ms"))
            #expect(fileBypassedBreakdown.contains("速度・キー変更（オフ）: 0.0 ms"))
            #expect(fileBypassedBreakdown.contains("OS 出力遅延: 1.4 ms"))
        }

        let fileTimePitch = AudioLatencyMetrics.filePlayback(
            FilePlaybackLatencyMetrics(
                dspLatencySeconds: 1024.0 / 48_000.0,
                timePitchLatencySeconds: 0.099_555,
                outputPresentationLatencySeconds: 0.001_437_5,
                sampleRate: 48_000.0,
                fftSize: 1024,
                isTimePitchActive: true
            )
        )
        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitViewModel.formatCompactLatency(fileTimePitch) == "Out 122 ms")
            #expect(!PhaslitViewModel.formatLatencyBreakdown(fileTimePitch).contains("off"))
            #expect(PhaslitViewModel.formatFFTPresetLabel(.standard) == "Standard (2048)")
            #expect(PhaslitViewModel.formatFFTPresetLabel(.lowLatency) == "Low Latency (1024)")
            let help = PhaslitViewModel.formatFFTPresetHelp(preset: .lowLatency, sampleRate: 48_000.0)
            #expect(help.contains("42.7 ms"))
            #expect(help.contains("21.3 ms"))
            #expect(help.contains("Low Latency"))
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitViewModel.formatCompactLatency(fileTimePitch) == "出力遅延 122 ms")
            #expect(!PhaslitViewModel.formatLatencyBreakdown(fileTimePitch).contains("オフ"))
            #expect(PhaslitViewModel.formatFFTPresetLabel(.standard) == "標準 (2048)")
            #expect(PhaslitViewModel.formatFFTPresetLabel(.lowLatency) == "低遅延 (1024)")
            let help = PhaslitViewModel.formatFFTPresetHelp(preset: .lowLatency, sampleRate: 48_000.0)
            #expect(help.contains("42.7 ms"))
            #expect(help.contains("21.3 ms"))
            #expect(help.contains("低遅延"))
        }
    }

    @Test("Switching FFT preset updates latency by ~21 ms, follows speed/device changes, and persists across restarts")
    func fftPresetSwitchingLatencyTrackingAndPersistence() throws {
        let settingsStore = InMemorySettingsStore()
        let liveBackend = MockAudioBackend()
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        #expect(viewModel.fftPreset == .standard)
        #expect(viewModel.latencyMetrics == nil)
        #expect(!viewModel.isLatencyTimerActive)

        // Start live capture -> latency metrics appear and polling timer starts.
        viewModel.start()
        let liveStandard = try #require(viewModel.latencyMetrics)
        #expect(viewModel.isLatencyTimerActive)
        #expect(liveStandard.fftSize == 2048)
        #expect(viewModel.compactLatencyText == "+66 ms")

        // Switch FFT 2048 -> 1024 while live capture is running -> session updates in place
        // without tearing down the Process Tap and latency drops ~21.3 ms.
        viewModel.selectFFTPreset(.lowLatency)
        #expect(viewModel.fftPreset == .lowLatency)
        #expect(liveBackend.createdSessions.count == 1)
        #expect(liveBackend.createdSessions[0].teardownCount == 0)
        #expect(liveBackend.createdSessions[0].inPlaceDSPUpdateCount == 1)
        #expect(settingsStore.load().fftPreset == .lowLatency)
        let liveLow = try #require(viewModel.latencyMetrics)
        #expect(liveLow.fftSize == 1024)
        #expect(viewModel.compactLatencyText == "+44 ms")
        let liveDeltaMs = (liveStandard.primaryLatencySeconds - liveLow.primaryLatencySeconds) * 1_000.0
        #expect(abs(liveDeltaMs - 21.333_333) < 1e-3)

        // Switch to file playback mode and play -> latency metrics reflect FFT 1024 and TimePitch state.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/demo.wav"))
        viewModel.playFile()
        let fileLow = try #require(viewModel.latencyMetrics)
        #expect(fileLow.fftSize == 1024)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.compactLatencyText == "Out 26 ms")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.compactLatencyText == "出力遅延 26 ms")
        }

        // Changing playback speed from 1.0x to 0.75x updates file latency immediately.
        viewModel.setPlaybackRate(0.75)
        let fileSlowed = try #require(viewModel.latencyMetrics)
        #expect(fileSlowed.primaryLatencySeconds > fileLow.primaryLatencySeconds + 0.05)

        // Returning to 1.0x removes TimePitch latency.
        viewModel.resetPlaybackRate()
        #expect(viewModel.latencyMetrics == fileLow)

        // Switching back to standard (2048) increases file latency by ~21.3 ms.
        viewModel.selectFFTPreset(.standard)
        let fileStandard = try #require(viewModel.latencyMetrics)
        let fileDeltaMs = (fileStandard.primaryLatencySeconds - fileLow.primaryLatencySeconds) * 1_000.0
        #expect(abs(fileDeltaMs - 21.333_333) < 1e-3)

        // Persist lowLatency and recreate ViewModel (simulating app restart).
        viewModel.selectFFTPreset(.lowLatency)
        viewModel.stopFile()
        #expect(viewModel.latencyMetrics == nil)
        #expect(!viewModel.isLatencyTimerActive)

        let restartedLiveBackend = MockAudioBackend()
        let restartedFileBackend = MockViewModelFileBackend()
        let restarted = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: restartedLiveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: restartedFileBackend),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restarted.shutdown() }

        #expect(restarted.fftPreset == .lowLatency)
        #expect(restartedLiveBackend.dspConfiguration == .lowLatency)
        #expect(restartedFileBackend.dspConfiguration == .lowLatency)
    }

    @Test("Transport toggle, live relative seek, and preset shortcut slots behave safely across states")
    func transportToggleRelativeSeekAndPresetShortcutSlots() throws {
        let liveBackend = MockAudioBackend()
        let fileBackend = MockViewModelFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        // togglePrimaryTransport in live capture mode starts and stops capture.
        viewModel.selectInputMode(.liveCapture)
        #expect(!viewModel.isActive)
        #expect(viewModel.togglePrimaryTransport())
        #expect(viewModel.isActive)
        #expect(viewModel.togglePrimaryTransport())
        #expect(!viewModel.isActive)

        // File mode without a loaded file ignores transport toggle and relative seek.
        viewModel.selectInputMode(.filePlayback)
        #expect(!viewModel.togglePrimaryTransport())
        let seekCountBeforeLoad = fileBackend.seekTargets.count
        viewModel.seekFile(by: 5.0)
        #expect(fileBackend.seekTargets.count == seekCountBeforeLoad)

        // Loaded file (120s): transport toggles play/pause.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/shortcut-vm.wav"))
        #expect(viewModel.togglePrimaryTransport())
        #expect(viewModel.isFilePlaying)
        #expect(viewModel.togglePrimaryTransport())
        #expect(!viewModel.isFilePlaying)

        // Relative seek uses live engine position rather than potentially stale polled currentTime.
        fileBackend.setPosition(10.0)
        viewModel.seekFile(to: 10.0)
        fileBackend.setPosition(22.0)
        viewModel.seekFile(by: 5.0)
        #expect(abs((fileBackend.seekTargets.last ?? -1) - 27.0) < 1e-6)

        // Clamps to [0, duration].
        viewModel.seekFile(by: -100.0)
        #expect(abs((fileBackend.seekTargets.last ?? -1) - 0.0) < 1e-6)
        viewModel.seekFile(by: 500.0)
        #expect(abs((fileBackend.seekTargets.last ?? -1) - 120.0) < 1e-6)

        // Ignores non-finite deltas and active seek scrubbing.
        let seekCountBeforeIgnored = fileBackend.seekTargets.count
        viewModel.seekFile(by: .nan)
        viewModel.seekFile(by: .infinity)
        viewModel.beginSeeking()
        viewModel.seekFile(by: 5.0)
        #expect(fileBackend.seekTargets.count == seekCountBeforeIgnored)
        viewModel.endSeeking(at: 15.0)
        #expect(abs((fileBackend.seekTargets.last ?? -1) - 15.0) < 1e-6)

        // shortcutPresets keeps built-in presets followed by user presets and caps at 9 items.
        let builtIns = viewModel.builtInPresets
        #expect(!builtIns.isEmpty)
        for index in 1...6 {
            _ = try viewModel.saveCurrentAsPreset(name: "User Slot \(index)")
        }
        let shortcutPresets = viewModel.shortcutPresets
        #expect(viewModel.allPresets.count > 9)
        #expect(shortcutPresets.count == 9)
        #expect(shortcutPresets.first?.id == builtIns.first?.id)
        #expect(shortcutPresets.last?.id == viewModel.allPresets[8].id)

        // applyPreset(atShortcutSlot:) applies valid 1...9 slots and rejects out-of-range slots.
        #expect(viewModel.applyPreset(atShortcutSlot: 1))
        #expect(viewModel.selectedPresetID == shortcutPresets[0].id)
        #expect(viewModel.applyPreset(atShortcutSlot: 9))
        #expect(viewModel.selectedPresetID == shortcutPresets[8].id)
        #expect(!viewModel.applyPreset(atShortcutSlot: 0))
        #expect(!viewModel.applyPreset(atShortcutSlot: 10))
        #expect(!viewModel.applyPreset(atShortcutSlot: -1))

        // Unregistered slot returns false when total presets are fewer than 9.
        let smallViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: MockViewModelFileBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: InMemorySettingsStore(),
            restorePersistedParameters: false,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { smallViewModel.shutdown() }
        let unregisteredSlot = smallViewModel.shortcutPresets.count + 1
        #expect(unregisteredSlot <= 9)
        #expect(!smallViewModel.applyPreset(atShortcutSlot: unregisteredSlot))
    }

    @Test(
        "Axis switching publishes to DSP store, updates axis-aware labels, applies Motion presets, and persists across restarts"
    )
    func axisSwitchingFormattingPresetsAndPersistence() throws {
        let suiteName = "io.github.shota-kamezawa.phaslit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        let parameterStore = SpatialParameterStore()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: parameterStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { viewModel.shutdown() }

        // Default axis is .space with Pan labels.
        #expect(viewModel.axis == .space)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.slitPositionLabel == "Pan")
            #expect(viewModel.slitPositionResetTitle == "Center")
            #expect(PhaslitViewModel.horizontalAxisTickLabels(for: .space) == ["L", "L50", "C", "R50", "R"])
            #expect(
                PhaslitViewModel.horizontalAxisTickLabels(for: .motion)
                    == ["Backing", "-0.5", "0", "+0.5", "Lead"]
            )
            #expect(PhaslitViewModel.formatAxisLabel(.space) == "Space")
            #expect(PhaslitViewModel.formatAxisLabel(.motion) == "Motion")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.slitPositionLabel == "左右位置")
            #expect(viewModel.slitPositionResetTitle == "中央")
            #expect(
                PhaslitViewModel.horizontalAxisTickLabels(for: .motion)
                    == ["伴奏", "-0.5", "0", "+0.5", "リード"]
            )
            #expect(PhaslitViewModel.formatAxisLabel(.space) == "左右")
            #expect(PhaslitViewModel.formatAxisLabel(.motion) == "動き")
        }
        #expect(viewModel.formattedSlitPosition == "C (0.00)")

        // Switching axis to .motion publishes lock-free and updates labels/formatting.
        viewModel.axis = .motion
        #expect(viewModel.axis == .motion)
        #expect(parameterStore.tryLoadRealtime()?.axis == .motion)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.slitPositionLabel == "Motion")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.slitPositionLabel == "動きの位置")
        }
        #expect(viewModel.slitPositionResetTitle == "0")
        #expect(viewModel.formattedSlitPosition == "0 (0.00)")

        viewModel.pan = 0.68
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedSlitPosition == "Lead +0.68")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.formattedSlitPosition == "リード +0.68")
        }
        viewModel.pan = -0.45
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.formattedSlitPosition == "Backing -0.45")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.formattedSlitPosition == "伴奏 -0.45")
        }
        viewModel.resetPan()
        #expect(viewModel.formattedSlitPosition == "0 (0.00)")
        #expect(PhaslitViewModel.formatPosition(.nan, axis: .motion) == "0 (0.00)")

        // Applying Motion built-in presets updates axis and DSP parameters while preserving bypass.
        viewModel.bypass = true
        #expect(viewModel.applyPreset(id: "builtin.mono-lead-riff"))
        #expect(viewModel.axis == .motion)
        #expect(viewModel.mode == .isolate)
        #expect(abs(viewModel.pan - 0.68) < 1e-4)
        #expect(abs(viewModel.width - 0.68) < 1e-4)
        #expect(abs(viewModel.depth - 0.95) < 1e-4)
        #expect(viewModel.hpfEnabled)
        #expect(abs(viewModel.hpfFrequencyHz - 180.0) < 0.5)
        #expect(viewModel.bypass)
        #expect(parameterStore.tryLoadRealtime()?.axis == .motion)
        #expect(viewModel.selectedPresetID == "builtin.mono-lead-riff")

        // Manual axis switch diverges from the active Motion preset.
        viewModel.axis = .space
        #expect(viewModel.selectedPresetID == nil)

        // Apply Mono Backing preset, then save a custom Motion user preset and simulate app restart.
        #expect(viewModel.applyPreset(id: "builtin.mono-backing"))
        #expect(viewModel.axis == .motion)
        #expect(viewModel.mode == .cut)
        #expect(abs(viewModel.width - 0.72) < 1e-4)
        #expect(viewModel.selectedPresetID == "builtin.mono-backing")

        let restartedStore = SpatialParameterStore()
        let restarted = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: MockAudioBackend()),
            parameterStore: restartedStore,
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        defer { restarted.shutdown() }

        #expect(restarted.axis == .motion)
        #expect(restarted.mode == .cut)
        #expect(restarted.selectedPresetID == "builtin.mono-backing")
        #expect(restartedStore.tryLoadRealtime()?.axis == .motion)

        // Existing Space built-in preset switches back to .space cleanly.
        #expect(restarted.applyPreset(id: "builtin.vocal-isolate"))
        #expect(restarted.axis == .space)
        #expect(restartedStore.tryLoadRealtime()?.axis == .space)
    }
}

// MARK: - Test Doubles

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

private final class MockPermissionChecker: AudioCapturePermissionChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: AudioCapturePermissionStatus

    var status: AudioCapturePermissionStatus {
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

    init(status: AudioCapturePermissionStatus) {
        self._status = status
    }

    func checkStatus() -> AudioCapturePermissionStatus {
        status
    }

    var systemSettingsURL: URL? {
        URL(string: CoreAudioCapturePermissionChecker.systemAudioRecordingSettingsURLString)
    }
}

private final class MockAudioSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    private let pitchControlStore: PitchShiftControlStore
    private let lock = NSLock()
    private var _dspConfiguration: DSPConfiguration
    private var _teardownCount = 0
    private var _inPlaceDSPUpdateCount = 0

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    var inPlaceDSPUpdateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _inPlaceDSPUpdateCount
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
        outputDevice: AudioOutputDevice,
        dspConfiguration: DSPConfiguration = .standard,
        pitchControlStore: PitchShiftControlStore = PitchShiftControlStore()
    ) {
        self.outputDevice = outputDevice
        self._dspConfiguration = dspConfiguration
        self.pitchControlStore = pitchControlStore
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _teardownCount == 0 else {
            return false
        }
        _dspConfiguration = configuration
        _inPlaceDSPUpdateCount += 1
        return true
    }

    func teardown() {
        lock.lock()
        defer { lock.unlock() }
        _teardownCount += 1
    }
}

private final class MockViewModelMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void

    init(onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void) {
        self.onEvent = onEvent
    }

    func emit(_ event: AudioSessionMonitorEvent) {
        onEvent(event)
    }

    func stop() {}
}

private final class MockViewModelMonitorFactory: AudioSessionMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _monitors: [MockViewModelMonitor] = []

    var monitors: [MockViewModelMonitor] {
        lock.lock()
        defer { lock.unlock() }
        return _monitors
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = MockViewModelMonitor(onEvent: onEvent)
        lock.lock()
        _monitors.append(monitor)
        lock.unlock()
        return monitor
    }
}

private final class MockAudioBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _outputDevice: AudioOutputDevice
    private var _dspConfiguration: DSPConfiguration = .standard
    private let pitchControlStore = PitchShiftControlStore()
    private var _createdSessions: [MockAudioSession] = []
    private var _nextError: (any Error)?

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

    var createdSessions: [MockAudioSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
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

    init(
        outputDevice: AudioOutputDevice = AudioOutputDevice(
            id: 77,
            uid: "StudioHeadphones",
            name: "Studio Headphones",
            sampleRate: 48_000
        )
    ) {
        self._outputDevice = outputDevice
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        lock.lock()
        defer { lock.unlock() }
        if let error = _nextError {
            _nextError = nil
            throw error
        }
        let session = MockAudioSession(
            outputDevice: _outputDevice,
            dspConfiguration: _dspConfiguration,
            pitchControlStore: pitchControlStore
        )
        _createdSessions.append(session)
        return session
    }
}

private final class MockViewModelFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var position: TimeInterval = 0
    private var rate: Float = AudioFilePlaybackSpeed.defaultRate
    private var transposeEnabled = false
    private var transpose: PitchTranspose = .zero
    private var activeLoopRange: AudioFileLoopRange?
    private var currentDSPConfiguration: DSPConfiguration = .standard
    private var handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?
    private var _seekTargets: [TimeInterval] = []
    private var _recordedRates: [Float] = []
    private var _recordedTransposes: [PitchTranspose] = []
    private var _recordedLoopRanges: [AudioFileLoopRange?] = []
    private var _unloadCount = 0

    let outputDevice = AudioOutputDevice(id: 88, uid: "StudioMonitor", name: "Studio Monitor", sampleRate: 48_000)

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return position
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return rate
    }

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return transposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return transpose
    }

    var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return activeLoopRange
    }

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return currentDSPConfiguration
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? {
        lock.lock()
        defer { lock.unlock() }
        guard currentState.isPlaying else {
            return nil
        }
        let sampleRate = outputDevice.sampleRate
        let bypassed = AudioFilePlaybackSpeed.isDefault(rate) && !transposeEnabled
        return AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: currentDSPConfiguration.fftSize,
            sampleRate: sampleRate,
            dspLatencySeconds: currentDSPConfiguration.latencySeconds(at: sampleRate),
            timePitchLatencySeconds: bypassed ? 0.0 : 0.09,
            isTimePitchBypassed: bypassed,
            outputPresentationLatencySeconds: 0.005
        )
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        lock.lock()
        currentDSPConfiguration = configuration
        lock.unlock()
    }

    var seekTargets: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return _seekTargets
    }

    var recordedRates: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRates
    }

    var recordedTransposes: [PitchTranspose] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedTransposes
    }

    var recordedLoopRanges: [AudioFileLoopRange?] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedLoopRanges
    }

    var unloadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _unloadCount
    }

    func setPosition(_ time: TimeInterval) {
        lock.lock()
        position = time
        lock.unlock()
    }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func loadFile(at url: URL) throws -> AudioFileMetadata {
        let metadata = AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: 120,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 5_760_000,
            formatLabel: AudioFileMetadata.formatLabel(for: url)
        )
        lock.lock()
        position = 0
        activeLoopRange = nil
        currentState = .stopped(file: metadata)
        lock.unlock()
        return metadata
    }

    func play() throws {
        lock.lock()
        guard let file = currentState.loadedFile else {
            lock.unlock()
            throw AudioFilePlaybackError.noFileLoaded
        }
        currentState = .playing(file: file, outputDevice: outputDevice)
        lock.unlock()
    }

    func pause() {
        lock.lock()
        if case .playing(let file, _) = currentState {
            currentState = .paused(file: file)
        }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        if let file = currentState.loadedFile {
            position = 0
            currentState = .stopped(file: file)
        }
        lock.unlock()
    }

    func seek(to time: TimeInterval) throws {
        lock.lock()
        guard let file = currentState.loadedFile else {
            lock.unlock()
            throw AudioFilePlaybackError.noFileLoaded
        }
        _seekTargets.append(time)
        position = min(max(time, 0), file.duration)
        lock.unlock()
    }

    func setPlaybackRate(_ newRate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(newRate)
        lock.lock()
        rate = clamped
        _recordedRates.append(clamped)
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ isEnabled: Bool) {
        lock.lock()
        transposeEnabled = isEnabled
        lock.unlock()
    }

    func setPitchTranspose(_ newTranspose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: newTranspose.semitones)
        lock.lock()
        transpose = sanitized
        _recordedTransposes.append(sanitized)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let range else {
            activeLoopRange = nil
            _recordedLoopRanges.append(nil)
            return
        }
        guard let file = currentState.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let validated: AudioFileLoopRange
        do {
            validated = try AudioFileLoopRange(start: range.start, end: range.end, fileDuration: file.duration)
        } catch {
            throw AudioFilePlaybackError.wrap(error)
        }
        activeLoopRange = validated
        _recordedLoopRanges.append(validated)
    }

    func releasePlaybackResources() {
        lock.lock()
        if let file = currentState.loadedFile {
            currentState = .stopped(file: file)
        }
        lock.unlock()
    }

    func unloadFile() {
        lock.lock()
        _unloadCount += 1
        position = 0
        activeLoopRange = nil
        currentState = .idle
        lock.unlock()
    }
}
