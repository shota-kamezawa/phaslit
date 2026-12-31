import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import PhaslitLocalization
import Testing

@testable import PhaslitApplication

@Suite("Presentation Bridge & Models Tests")
@MainActor
struct PresentationBridgeTests {
    @Test("LatencyBadgePresentation formats live capture, file playback, and input monitor metrics accurately")
    func latencyBadgePresentationFormatting() {
        PhaslitL10n.withLanguage(.en) {
            let livePresentation = LatencyBadgePresentation(
                audioLatency: .liveCapture(
                    LiveCaptureLatencyMetrics(
                        dspLatencySeconds: 2048.0 / 48_000.0,
                        audioIOBufferLatencySeconds: 1024.0 / 48_000.0,
                        outputDeviceLatencySeconds: 480.0 / 48_000.0,
                        sampleRate: 48_000.0,
                        fftSize: 2048,
                        ioBufferFrameSize: 512,
                        isMeasured: true
                    )
                )
            )
            #expect(livePresentation.popoverTitle == "Live Input Latency")
            #expect(livePresentation.headlineValue.hasPrefix("+"))
            #expect(livePresentation.primaryRows.count == 3)
            #expect(livePresentation.primaryRows[0].label == "DSP (STFT 2048)")
            #expect(livePresentation.primaryRows[1].id == "pitch-shift")
            #expect(livePresentation.primaryRows[1].label == "Pitch Shift (Bypassed)")
            #expect(livePresentation.primaryRows[1].value == "0.0 ms")
            #expect(livePresentation.primaryRows[1].isSecondary)
            #expect(livePresentation.primaryRows[2].label.contains("Measured"))
            #expect(livePresentation.primaryRows[2].label.contains("512 fr"))
            #expect(livePresentation.secondaryRow?.label == "Output Device (Ref)")
            #expect(livePresentation.footnote != nil)
            #expect(livePresentation.tooltipText.contains("Pitch shift (bypassed): 0.0 ms"))

            let activeLivePresentation = LatencyBadgePresentation(
                audioLatency: .liveCapture(
                    LiveCaptureLatencyMetrics(
                        dspLatencySeconds: 2048.0 / 48_000.0,
                        audioIOBufferLatencySeconds: 1024.0 / 48_000.0,
                        outputDeviceLatencySeconds: 480.0 / 48_000.0,
                        sampleRate: 48_000.0,
                        fftSize: 2048,
                        ioBufferFrameSize: 512,
                        isMeasured: true,
                        pitchShiftLatencySeconds: 4096.0 / 48_000.0,
                        isPitchShiftActive: true
                    )
                )
            )
            #expect(activeLivePresentation.compactText == "+149 ms")
            #expect(activeLivePresentation.headlineValue == "+149.3 ms")
            #expect(activeLivePresentation.primaryRows.count == 3)
            #expect(activeLivePresentation.primaryRows[1].label == "Pitch Shift (NewTimePitch)")
            #expect(activeLivePresentation.primaryRows[1].value == "85.3 ms")
            #expect(!activeLivePresentation.primaryRows[1].isSecondary)
            #expect(activeLivePresentation.tooltipText.contains("Pitch shift (NewTimePitch): 85.3 ms"))
            #expect(!activeLivePresentation.tooltipText.contains("bypassed"))

            let filePresentation = LatencyBadgePresentation(
                audioLatency: .filePlayback(
                    FilePlaybackLatencyMetrics(
                        dspLatencySeconds: 2048.0 / 48_000.0,
                        timePitchLatencySeconds: 0.0,
                        outputPresentationLatencySeconds: 0.005,
                        sampleRate: 48_000.0,
                        fftSize: 2048,
                        isTimePitchActive: false
                    )
                )
            )
            #expect(filePresentation.popoverTitle == "File Playback Latency")
            #expect(filePresentation.primaryRows.count == 3)
            #expect(filePresentation.primaryRows[1].label == "TimePitch (Bypassed)")
            #expect(filePresentation.primaryRows[1].isSecondary)
            #expect(filePresentation.secondaryRow == nil)

            let activeFilePresentation = LatencyBadgePresentation(
                audioLatency: .filePlayback(
                    FilePlaybackLatencyMetrics(
                        dspLatencySeconds: 2048.0 / 48_000.0,
                        timePitchLatencySeconds: 0.085,
                        outputPresentationLatencySeconds: 0.005,
                        sampleRate: 48_000.0,
                        fftSize: 2048,
                        isTimePitchActive: true
                    )
                )
            )
            #expect(activeFilePresentation.primaryRows[1].label == "TimePitch (Speed/Key)")
            #expect(!activeFilePresentation.primaryRows[1].isSecondary)

            let monitorPresentation = LatencyBadgePresentation(
                inputMonitorLatency: InputMonitorLatencyMetrics(
                    inputDeviceLatencySeconds: 0.0022,
                    audioIOBufferLatencySeconds: 0.0054,
                    outputDeviceLatencySeconds: 0.0018,
                    sampleRate: 48_000.0,
                    ioBufferFrameSize: 128,
                    isAggregateDevice: true,
                    isMeasured: true
                )
            )
            #expect(monitorPresentation.compactText == "9.4 ms")
            #expect(monitorPresentation.popoverTitle == "Input Monitor Latency")
            #expect(monitorPresentation.primaryRows.count == 3)
            #expect(monitorPresentation.secondaryRow?.value.contains("Private Aggregate") == true)
            #expect(monitorPresentation.secondaryRow?.value.contains("48 kHz") == true)
            #expect(monitorPresentation.footnote != nil)
        }
    }

    @Test("PhaslitViewModel presentation bridge exposes audio-free source selection and playback metadata")
    func viewModelPresentationBridge() {
        let playingProcess = AudioProcess(
            id: 101,
            pid: 5001,
            bundleID: "com.example.Player",
            name: "Player",
            isRunning: true,
            isRunningOutput: true
        )
        let idleProcess = AudioProcess(
            id: 102,
            pid: 5002,
            bundleID: "com.example.Idle",
            name: "IdleApp",
            isRunning: true,
            isRunningOutput: false
        )
        let fileBackend = MockFilePlaybackBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: PresentationStubLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [playingProcess, idleProcess] },
            observerStarter: { _ in {} }
        )

        viewModel.refreshProcesses()
        #expect(viewModel.systemAudioSourceOption.isSystemAudio)
        #expect(viewModel.processSourceOptions.count == 2)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.processSourceOptions[0].label == "Player (Playing)")
            #expect(viewModel.processSourceOptions[1].label == "IdleApp")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.processSourceOptions[0].label == "Player（再生中）")
            #expect(viewModel.processSourceOptions[1].label == "IdleApp")
        }
        #expect(viewModel.selectedSourceOptionID == viewModel.systemAudioSourceOption.id)

        let targetOptionID = viewModel.processSourceOptions[0].id
        viewModel.selectSource(optionID: targetOptionID)
        #expect(viewModel.selectedSource == .process(playingProcess))
        #expect(viewModel.selectedSourceOptionID == targetOptionID)

        viewModel.selectSource(optionID: viewModel.systemAudioSourceOption.id)
        #expect(viewModel.selectedSource == .systemAudio)

        #expect(!viewModel.hasLoadedAudioFile)
        #expect(!viewModel.isFilePlaying)
        #expect(viewModel.loadedFileName == nil)
        #expect(viewModel.loadedFileSummary == nil)
        #expect(!viewModel.hasAnyLoopPoint)

        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        #expect(viewModel.hasLoadedAudioFile)
        #expect(viewModel.loadedFileName == "track.wav")
        #expect(viewModel.loadedFileSummary != nil)
        #expect(PhaslitViewModel.playbackSpeedRange == AudioFilePlaybackSpeed.range)
        #expect(PhaslitViewModel.playbackSpeedPresets == AudioFilePlaybackSpeed.presets)
    }

    @Test("InputMonitorViewModel presentation bridge maps devices, channels, buffer sizes, and level display")
    func inputMonitorPresentationBridge() {
        let usb = AudioInputDevice(
            id: 42,
            uid: "usb-interface",
            name: "USB Audio",
            inputChannelCount: 4,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: true
        )
        let engine = InputMonitorAudioEngine(
            backend: PresentationStubMonitorBackend(),
            permissionChecker: PresentationStubMicChecker(),
            deviceCatalog: PresentationStubInputCatalog(devices: [usb], defaultDevice: usb)
        )
        let monitor = InputMonitorViewModel(
            engine: engine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { nil }
        )
        monitor.refreshInputDevices()

        #expect(InputMonitorViewModel.gainRange == InputMonitorParameters.gainRange)
        #expect(InputMonitorViewModel.bufferSizeOptions.map(\.id) == [64, 128, 256, 512])
        #expect(monitor.deviceOptions.count == 1)
        #expect(monitor.deviceOptions[0].id == "usb-interface")
        #expect(monitor.resolvedSelectedInputDeviceUID == "usb-interface")
        #expect(!monitor.channelOptions.isEmpty)

        if let secondChannel = monitor.channelOptions.dropFirst().first {
            monitor.selectChannelOption(id: secondChannel.id)
            #expect(monitor.selectedChannelOptionID == secondChannel.id)
        }

        monitor.selectBufferSize(frames: 256)
        #expect(monitor.selectedBufferSizeFrames == 256)
        PhaslitL10n.withLanguage(.en) {
            #expect(monitor.inactiveBufferEstimateText.contains("256 frames"))
            #expect(monitor.inactiveBufferEstimateText.contains("48 kHz"))
        }

        let display = InputMonitorLevelDisplay(snapshot: .silent)
        #expect(InputMonitorLevelMeterMath.formatPeakDecibels(display, isRunning: true) == "-∞ dB")
    }

    @Test("PhaslitViewModel presentation bridge exposes output device options and selection mapping")
    func outputDevicePresentationBridge() {
        let speakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let dac = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let catalog = PresentationStubOutputCatalog(devices: [speakers, dac], defaultDevice: speakers)
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: PresentationStubLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: MockFilePlaybackBackend()),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: catalog
        )

        #expect(viewModel.systemDefaultOutputDeviceOption.isSystemDefaultOption)
        PhaslitL10n.withLanguage(.en) {
            #expect(viewModel.systemDefaultOutputDeviceOption.label == "System Default (MacBook Pro スピーカー)")
            #expect(viewModel.outputDeviceOptions[0].label == "MacBook Pro スピーカー (48 kHz)")
            #expect(viewModel.outputDeviceOptions[1].label == "USB DAC (96 kHz)")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(viewModel.systemDefaultOutputDeviceOption.label == "システムデフォルト（MacBook Pro スピーカー）")
            #expect(viewModel.outputDeviceOptions[0].label == "MacBook Pro スピーカー（48 kHz）")
            #expect(viewModel.outputDeviceOptions[1].label == "USB DAC（96 kHz）")
        }
        #expect(viewModel.selectedOutputDeviceOptionID == viewModel.systemDefaultOutputDeviceOption.id)
        #expect(viewModel.outputDeviceOptions.count == 2)
        #expect(viewModel.orphanedOutputDeviceOption == nil)

        let dacOptionID = viewModel.outputDeviceOptions[1].id
        viewModel.selectOutputDevice(optionID: dacOptionID)
        #expect(viewModel.outputDeviceSelection == .device(uid: "usb-dac"))
        #expect(viewModel.selectedOutputDeviceOptionID == dacOptionID)

        viewModel.selectOutputDevice(optionID: viewModel.systemDefaultOutputDeviceOption.id)
        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(viewModel.selectedOutputDeviceOptionID == viewModel.systemDefaultOutputDeviceOption.id)

        // When no default output device is reported, the system default label degrades cleanly.
        let emptyViewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: PresentationStubLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: MockFilePlaybackBackend()),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: PresentationStubOutputCatalog(devices: [], defaultDevice: nil)
        )
        emptyViewModel.selectOutputDevice(.device(uid: "offline-dac"))
        PhaslitL10n.withLanguage(.en) {
            #expect(emptyViewModel.systemDefaultOutputDeviceOption.label == "System Default")
            #expect(emptyViewModel.orphanedOutputDeviceOption?.label == "Disconnected Device (offline-dac)")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(emptyViewModel.systemDefaultOutputDeviceOption.label == "システムデフォルト")
            #expect(emptyViewModel.orphanedOutputDeviceOption?.label == "切断されたデバイス（offline-dac）")
        }
        #expect(emptyViewModel.orphanedOutputDeviceOption?.isOrphaned == true)
    }
}

private struct PresentationStubOutputCatalog: AudioOutputDeviceCataloging {
    let devices: [AudioOutputDevice]
    let defaultDevice: AudioOutputDevice?
    func fetchOutputDevices() throws -> [AudioOutputDevice] { devices }
    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? { defaultDevice }
}

private final class PresentationStubLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(id: 1, uid: "out", name: "Speakers", sampleRate: 48_000)
    func teardown() {}
}

private final class PresentationStubLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        PresentationStubLiveSession()
    }
}

private struct PresentationStubMicChecker: MicrophonePermissionChecking {
    func checkStatus() -> MicrophonePermissionStatus { .authorized }
    func requestAccess() async -> MicrophonePermissionStatus { .authorized }
    var systemSettingsURL: URL? { nil }
}

private struct PresentationStubInputCatalog: AudioInputDeviceCataloging {
    let devices: [AudioInputDevice]
    let defaultDevice: AudioInputDevice?
    func fetchInputDevices() throws -> [AudioInputDevice] { devices }
    func fetchDefaultInputDevice() throws -> AudioInputDevice? { defaultDevice }
}

private final class PresentationStubMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice = AudioOutputDevice(id: 2, uid: "out", name: "Out", sampleRate: 48_000)
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = true
    let levelSnapshot: InputMonitorLevelSnapshot = .silent
    let latencyMetrics: InputMonitorLatencyMetrics? = nil

    init(inputDevice: AudioInputDevice, bufferSize: InputMonitorBufferSize) {
        self.inputDevice = inputDevice
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
    }

    func teardown() {}
}

private final class PresentationStubMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        PresentationStubMonitorSession(inputDevice: inputDevice, bufferSize: bufferSize)
    }
}
