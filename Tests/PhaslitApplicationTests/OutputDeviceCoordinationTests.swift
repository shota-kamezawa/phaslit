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

@Suite("Output Device Coordination Tests")
@MainActor
struct OutputDeviceCoordinationTests {
    @Test("selectOutputDevice synchronizes all 3 engines and persists selectedOutputDeviceUID")
    func selectOutputDeviceSynchronizesAllThreeEnginesAndPersists() async throws {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel

        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(fixtures.liveEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.fileEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.monitorEngine.outputDeviceSelection == .systemDefault)

        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))

        #expect(viewModel.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))
        #expect(fixtures.liveEngine.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))
        #expect(fixtures.fileEngine.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))
        #expect(fixtures.monitorEngine.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))
        #expect(viewModel.inputMonitor.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))
        #expect(fixtures.fileBackend.recordedOutputDeviceSelections.last == .device(uid: fixtures.usbDAC.uid))
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == fixtures.usbDAC.uid)

        // Live capture, file playback, and input monitor all start with the shared explicit selection.
        viewModel.start()
        #expect(fixtures.liveBackend.recordedOutputDeviceSelections.last == .device(uid: fixtures.usbDAC.uid))
        #expect(viewModel.activeOutputDevice == fixtures.usbDAC)

        await viewModel.inputMonitor.startMonitoringAsync()
        #expect(viewModel.inputMonitor.isRunning)
        #expect(fixtures.monitorBackend.recordedOutputDeviceSelections.last == .device(uid: fixtures.usbDAC.uid))
        #expect(viewModel.inputMonitor.effectiveOutputDevice == fixtures.usbDAC)

        // Switching to file playback tears down live capture while input monitor keeps running in parallel.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/track.wav"))
        viewModel.playFile()
        #expect(viewModel.inputMode == .filePlayback)
        #expect(viewModel.isFilePlaying)
        #expect(viewModel.inputMonitor.isRunning)
        #expect(fixtures.liveEngine.state == .stopped)
        #expect(fixtures.fileEngine.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))

        viewModel.selectOutputDevice(.systemDefault)
        #expect(fixtures.liveEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.fileEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.monitorEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == nil)

        viewModel.shutdown()
    }

    @Test("AudioOutputDeviceObserver updates device list in real time and stops cleanly without leaks")
    func observerUpdatesInRealTimeAndStopsCleanly() async {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel

        viewModel.startObservingProcesses()
        #expect(fixtures.observerFactory.createdObservers.count == 1)
        let observer = fixtures.observerFactory.createdObservers[0]
        #expect(observer.startCount == 1)
        #expect(observer.stopCount == 0)

        // Calling startObservingOutputDevices again is idempotent.
        viewModel.startObservingOutputDevices()
        #expect(fixtures.observerFactory.createdObservers.count == 1)
        #expect(observer.startCount == 1)

        // Simulate hot-plugging a new output device and switching default output.
        let headphones = AudioOutputDevice(
            id: 30,
            uid: "bt-headphones",
            name: "Studio Headphones",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .bluetooth,
            isDefault: true
        )
        let nonDefaultSpeakers = AudioOutputDevice(
            id: fixtures.builtInSpeakers.id,
            uid: fixtures.builtInSpeakers.uid,
            name: fixtures.builtInSpeakers.name,
            outputChannelCount: fixtures.builtInSpeakers.outputChannelCount,
            sampleRate: fixtures.builtInSpeakers.sampleRate,
            transportType: fixtures.builtInSpeakers.transportType,
            isDefault: false
        )
        fixtures.outputCatalog.setDevices([headphones, nonDefaultSpeakers, fixtures.usbDAC], defaultDevice: headphones)
        observer.emit(.deviceListChanged)

        await Task.yield()
        await Task.yield()

        #expect(
            viewModel.outputDevices.map(\.uid) == ["bt-headphones", fixtures.builtInSpeakers.uid, fixtures.usbDAC.uid])
        #expect(viewModel.defaultOutputDevice == headphones)
        #expect(viewModel.effectiveOutputDevice == headphones)

        viewModel.stopObservingProcesses()
        #expect(observer.stopCount == 1)

        // Re-starting creates a fresh observer and shutdown stops it cleanly.
        viewModel.startObservingOutputDevices()
        #expect(fixtures.observerFactory.createdObservers.count == 2)
        viewModel.shutdown()
        #expect(fixtures.observerFactory.createdObservers[1].stopCount == 1)
    }

    @Test("Unavailable persisted selectedOutputDeviceUID falls back to system default on startup and notifies")
    func unavailablePersistedOutputDeviceFallsBackOnStartup() {
        let initialSettings = PersistedAppSettings(selectedOutputDeviceUID: "missing-usb-dac")
        let fixtures = makeFixtures(initialSettings: initialSettings)
        let viewModel = fixtures.viewModel

        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(fixtures.liveEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.fileEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.monitorEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == nil)
        #expect(viewModel.statusNotice?.contains(fixtures.builtInSpeakers.name) == true)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("Fallback events across live, file, and input monitor sync all 3 engines and deduplicate notice")
    func fallbackEventsSyncAllEnginesAndDeduplicateNotice() async {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel

        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        viewModel.start()
        await viewModel.inputMonitor.startMonitoringAsync()
        #expect(viewModel.outputDeviceSelection == .device(uid: fixtures.usbDAC.uid))

        // Simulate simultaneous fallback events from live capture, file playback, and input monitor
        // when the pinned USB DAC is unplugged.
        viewModel.handleEngineEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fixtures.builtInSpeakers
            )
        )
        let firstNotice = viewModel.statusNotice
        #expect(firstNotice?.contains(fixtures.builtInSpeakers.name) == true)
        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(fixtures.liveEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.fileEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.monitorEngine.outputDeviceSelection == .systemDefault)
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == nil)

        // Subsequent fallback events for the same disconnect do not overwrite or create duplicate banners.
        viewModel.dismissStatusNotice()
        #expect(viewModel.statusNotice == nil)

        viewModel.handleFileEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fixtures.builtInSpeakers
            )
        )
        viewModel.inputMonitor.handleEngineEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fixtures.builtInSpeakers
            )
        )
        #expect(viewModel.statusNotice == nil)
        #expect(viewModel.inputMonitor.statusNotice == nil)

        // Selecting another explicit device resets the deduplication key so a future fallback notifies again.
        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        viewModel.inputMonitor.handleEngineEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fixtures.builtInSpeakers
            )
        )
        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(viewModel.statusNotice?.contains(fixtures.builtInSpeakers.name) == true)
        #expect(viewModel.inputMonitor.statusNotice == nil)

        viewModel.shutdown()
    }

    @Test("InputMonitor feedback risk and output label follow resolved output device without auto-stop or auto-mute")
    func feedbackRiskAndOutputLabelFollowResolvedOutputDevice() async {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel
        let monitor = viewModel.inputMonitor

        monitor.refreshInputDevices()
        // Built-in mic + system default (built-in speakers) -> feedback risk active while stopped.
        #expect(monitor.selectedInputDevice == fixtures.builtInMic)
        #expect(monitor.effectiveOutputDevice == fixtures.builtInSpeakers)
        #expect(monitor.effectiveOutputDeviceLabel == "MacBook Pro スピーカー (48 kHz)")
        #expect(monitor.hasFeedbackRisk)

        // Switching shared output to external USB DAC clears feedback risk and updates output label.
        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        #expect(monitor.effectiveOutputDevice == fixtures.usbDAC)
        #expect(monitor.effectiveOutputDeviceLabel == "USB DAC (96 kHz)")
        #expect(!monitor.hasFeedbackRisk)

        // Start input monitoring on USB DAC (safe, unmuted).
        await monitor.startMonitoringAsync()
        #expect(monitor.isRunning)
        #expect(!monitor.isMuted)
        #expect(!monitor.hasFeedbackRisk)

        // Unplug fallback back to built-in speakers re-enables feedback risk warning
        // WITHOUT auto-stopping or auto-muting input monitor.
        monitor.handleEngineEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fixtures.builtInSpeakers
            )
        )
        monitor.handleEngineEvent(
            .stateChanged(
                .running(
                    inputDevice: fixtures.builtInMic,
                    outputDevice: fixtures.builtInSpeakers,
                    bufferSize: monitor.bufferSize
                )
            )
        )
        #expect(monitor.hasFeedbackRisk)
        #expect(monitor.effectiveOutputDeviceLabel == "MacBook Pro スピーカー (48 kHz)")
        #expect(monitor.isRunning)
        #expect(!monitor.isMuted)

        viewModel.shutdown()
    }

    @Test("Subsequent reconfigured events after fallback do not overwrite or duplicate fallback notice")
    func reconfiguredEventsAfterFallbackDoNotOverwriteNotice() {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel

        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        viewModel.handleOutputDeviceFallback(
            unavailableDeviceUID: fixtures.usbDAC.uid,
            fallbackDevice: fixtures.builtInSpeakers
        )
        let fallbackNotice = viewModel.statusNotice
        #expect(
            fallbackNotice
                == PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: fixtures.builtInSpeakers))

        // Engine-level reconfigured events emitted right after fallback must not overwrite or duplicate the banner.
        viewModel.handleEngineEvent(
            .reconfigured(
                reason: .outputDeviceSelectionChanged,
                outputDevice: fixtures.builtInSpeakers
            )
        )
        viewModel.handleFileEvent(
            .outputDeviceReconfigured(outputDevice: fixtures.builtInSpeakers)
        )
        viewModel.inputMonitor.handleEngineEvent(
            .reconfigured(
                reason: .outputDeviceSelectionChanged,
                inputDevice: fixtures.builtInMic,
                outputDevice: fixtures.builtInSpeakers,
                isAggregateDevice: true
            )
        )
        #expect(viewModel.statusNotice == fallbackNotice)
        #expect(viewModel.inputMonitor.statusNotice == nil)

        // Manual switch to another device clears fallback suppression so normal switch notices appear again.
        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        viewModel.handleEngineEvent(
            .reconfigured(
                reason: .outputDeviceSelectionChanged,
                outputDevice: fixtures.usbDAC
            )
        )
        #expect(
            viewModel.statusNotice
                == PhaslitFormatting.formatReconfiguredNotice(
                    reason: .outputDeviceSelectionChanged,
                    outputDevice: fixtures.usbDAC
                )
        )

        // Sample-rate reconfiguration in input monitor is not suppressed.
        viewModel.selectOutputDevice(.systemDefault)
        viewModel.inputMonitor.handleEngineEvent(
            .reconfigured(
                reason: .outputSampleRateChanged(previous: 48_000, current: 96_000),
                inputDevice: fixtures.builtInMic,
                outputDevice: fixtures.builtInSpeakers,
                isAggregateDevice: true
            )
        )
        #expect(viewModel.inputMonitor.statusNotice != nil)

        viewModel.shutdown()
    }

    @Test("Engine fallback updates defaultOutputDevice even before catalog refresh")
    func engineFallbackUpdatesDefaultOutputDeviceBeforeCatalogRefresh() {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel

        let fallbackHeadphones = AudioOutputDevice(
            id: 40,
            uid: "fallback-headphones",
            name: "Fallback Headphones",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .bluetooth,
            isDefault: true
        )

        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        viewModel.handleEngineEvent(
            .outputDeviceFallbackToSystemDefault(
                unavailableDeviceUID: fixtures.usbDAC.uid,
                fallbackDevice: fallbackHeadphones
            )
        )

        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(viewModel.defaultOutputDevice == fallbackHeadphones)
        PhaslitL10n.withLanguage(.en) {
            #expect(
                viewModel.systemDefaultOutputDeviceOption.label
                    == "System Default (\(fallbackHeadphones.name))"
            )
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(
                viewModel.systemDefaultOutputDeviceOption.label
                    == "システムデフォルト（\(fallbackHeadphones.name)）"
            )
        }

        viewModel.shutdown()
    }

    @Test("Stopped unplug fallback and default output change update persistence, notice, and feedback risk")
    func stoppedUnplugAndDefaultChangeUpdateFeedbackRiskAndPersistence() async {
        let fixtures = makeFixtures()
        let viewModel = fixtures.viewModel
        let monitor = viewModel.inputMonitor
        monitor.refreshInputDevices()
        viewModel.startObservingOutputDevices()
        let observer = fixtures.observerFactory.createdObservers[0]

        // Pin USB DAC while stopped -> no feedback risk.
        viewModel.selectOutputDevice(.device(uid: fixtures.usbDAC.uid))
        #expect(!monitor.hasFeedbackRisk)
        #expect(monitor.effectiveOutputDeviceLabel == "USB DAC (96 kHz)")
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == fixtures.usbDAC.uid)

        // Unplug USB DAC while all engines are stopped.
        fixtures.outputCatalog.setDevices([fixtures.builtInSpeakers], defaultDevice: fixtures.builtInSpeakers)
        observer.emit(.deviceListChanged)
        await Task.yield()
        await Task.yield()

        #expect(viewModel.outputDeviceSelection == .systemDefault)
        #expect(fixtures.settingsStore.load().selectedOutputDeviceUID == nil)
        #expect(viewModel.statusNotice?.contains(fixtures.builtInSpeakers.name) == true)
        #expect(monitor.hasFeedbackRisk)
        #expect(monitor.effectiveOutputDeviceLabel == "MacBook Pro スピーカー (48 kHz)")

        // While following system default, default output switches to USB DAC -> clears feedback risk.
        let nonDefaultSpeakers = AudioOutputDevice(
            id: fixtures.builtInSpeakers.id,
            uid: fixtures.builtInSpeakers.uid,
            name: fixtures.builtInSpeakers.name,
            outputChannelCount: fixtures.builtInSpeakers.outputChannelCount,
            sampleRate: fixtures.builtInSpeakers.sampleRate,
            transportType: fixtures.builtInSpeakers.transportType,
            isDefault: false
        )
        let defaultDAC = AudioOutputDevice(
            id: fixtures.usbDAC.id,
            uid: fixtures.usbDAC.uid,
            name: fixtures.usbDAC.name,
            outputChannelCount: fixtures.usbDAC.outputChannelCount,
            sampleRate: fixtures.usbDAC.sampleRate,
            transportType: fixtures.usbDAC.transportType,
            isDefault: true
        )
        fixtures.outputCatalog.setDevices([nonDefaultSpeakers, defaultDAC], defaultDevice: defaultDAC)
        observer.emit(.defaultOutputDeviceChanged)
        await Task.yield()
        await Task.yield()

        #expect(!monitor.hasFeedbackRisk)
        #expect(monitor.effectiveOutputDeviceLabel == "USB DAC (96 kHz)")

        // Switching system default back to built-in speakers restores feedback risk.
        fixtures.outputCatalog.setDevices(
            [fixtures.builtInSpeakers, fixtures.usbDAC], defaultDevice: fixtures.builtInSpeakers)
        observer.emit(.defaultOutputDeviceChanged)
        await Task.yield()
        await Task.yield()

        #expect(monitor.hasFeedbackRisk)
        #expect(monitor.effectiveOutputDeviceLabel == "MacBook Pro スピーカー (48 kHz)")

        viewModel.shutdown()
    }

    // MARK: - Fixture Builder

    private struct Fixtures {
        let builtInSpeakers: AudioOutputDevice
        let usbDAC: AudioOutputDevice
        let builtInMic: AudioInputDevice
        let outputCatalog: MutableOutputDeviceCatalog
        let observerFactory: RecordingOutputDeviceObserverFactory
        let liveBackend: CoordinationMockLiveBackend
        let fileBackend: MockFilePlaybackBackend
        let monitorBackend: CoordinationMockMonitorBackend
        let liveEngine: ProcessTapAudioEngine
        let fileEngine: AudioFilePlaybackEngine
        let monitorEngine: InputMonitorAudioEngine
        let settingsStore: InMemorySettingsStore
        let viewModel: PhaslitViewModel
    }

    private func makeFixtures(
        initialSettings: PersistedAppSettings = PersistedAppSettings()
    ) -> Fixtures {
        let builtInSpeakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro スピーカー",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let usbDAC = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let builtInMic = AudioInputDevice(
            id: 100,
            uid: "builtin-mic",
            name: "MacBook Pro マイク",
            inputChannelCount: 1,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )

        let outputCatalog = MutableOutputDeviceCatalog(
            devices: [builtInSpeakers, usbDAC],
            defaultDevice: builtInSpeakers
        )
        let observerFactory = RecordingOutputDeviceObserverFactory()
        let liveBackend = CoordinationMockLiveBackend(catalog: outputCatalog)
        let fileBackend = MockFilePlaybackBackend()
        let monitorBackend = CoordinationMockMonitorBackend(catalog: outputCatalog)

        let liveEngine = ProcessTapAudioEngine(
            backend: liveBackend,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let fileEngine = AudioFilePlaybackEngine(backend: fileBackend)
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: CoordinationStubMicChecker(),
            deviceCatalog: CoordinationStubInputCatalog(devices: [builtInMic], defaultDevice: builtInMic),
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0
        )
        let inputMonitor = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { outputCatalog.currentDefaultDevice() }
        )

        let settingsStore = InMemorySettingsStore(initial: initialSettings)
        let viewModel = PhaslitViewModel(
            engine: liveEngine,
            fileEngine: fileEngine,
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            outputDeviceCatalog: outputCatalog,
            outputDeviceObserverFactory: observerFactory,
            inputMonitor: inputMonitor
        )

        return Fixtures(
            builtInSpeakers: builtInSpeakers,
            usbDAC: usbDAC,
            builtInMic: builtInMic,
            outputCatalog: outputCatalog,
            observerFactory: observerFactory,
            liveBackend: liveBackend,
            fileBackend: fileBackend,
            monitorBackend: monitorBackend,
            liveEngine: liveEngine,
            fileEngine: fileEngine,
            monitorEngine: monitorEngine,
            settingsStore: settingsStore,
            viewModel: viewModel
        )
    }
}

// MARK: - Test Doubles

private final class MutableOutputDeviceCatalog: AudioOutputDeviceCataloging, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [AudioOutputDevice]
    private var defaultDevice: AudioOutputDevice?

    init(devices: [AudioOutputDevice], defaultDevice: AudioOutputDevice?) {
        self.devices = devices
        self.defaultDevice = defaultDevice
    }

    func setDevices(_ newDevices: [AudioOutputDevice], defaultDevice newDefault: AudioOutputDevice?) {
        lock.lock()
        devices = newDevices
        defaultDevice = newDefault
        lock.unlock()
    }

    func currentDefaultDevice() -> AudioOutputDevice? {
        lock.lock()
        defer { lock.unlock() }
        return defaultDevice
    }

    func fetchOutputDevices() throws -> [AudioOutputDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devices
    }

    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
        lock.lock()
        defer { lock.unlock() }
        return defaultDevice
    }

    func resolve(_ selection: AudioOutputDeviceSelection) throws -> AudioOutputDeviceResolution {
        try AudioOutputDeviceCatalog.resolveOutputDevice(for: selection, using: self)
    }
}

private final class RecordingOutputDeviceObserver: AudioOutputDeviceObserving, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (AudioOutputDeviceChangeEvent) -> Void
    private var _startCount = 0
    private var _stopCount = 0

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

    init(onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        lock.lock()
        _startCount += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        _stopCount += 1
        lock.unlock()
    }

    func emit(_ event: AudioOutputDeviceChangeEvent) {
        onEvent(event)
    }
}

private final class RecordingOutputDeviceObserverFactory: AudioOutputDeviceObserverFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _createdObservers: [RecordingOutputDeviceObserver] = []

    var createdObservers: [RecordingOutputDeviceObserver] {
        lock.lock()
        defer { lock.unlock() }
        return _createdObservers
    }

    func makeObserver(
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
    ) -> any AudioOutputDeviceObserving {
        let observer = RecordingOutputDeviceObserver(onEvent: onEvent)
        lock.lock()
        _createdObservers.append(observer)
        lock.unlock()
        return observer
    }
}

private final class CoordinationMockLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    let outputDeviceResolution: AudioOutputDeviceResolution

    init(resolution: AudioOutputDeviceResolution) {
        self.outputDevice = resolution.device
        self.outputDeviceResolution = resolution
    }

    func teardown() {}
}

private final class CoordinationMockLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let catalog: MutableOutputDeviceCatalog
    private var _recordedOutputDeviceSelections: [AudioOutputDeviceSelection] = []

    var recordedOutputDeviceSelections: [AudioOutputDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedOutputDeviceSelections
    }

    init(catalog: MutableOutputDeviceCatalog) {
        self.catalog = catalog
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        try startSession(for: source, outputDeviceSelection: .systemDefault)
    }

    func startSession(
        for source: AudioCaptureSource,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any AudioPassthroughSession {
        lock.lock()
        _recordedOutputDeviceSelections.append(outputDeviceSelection)
        lock.unlock()
        let resolution = try catalog.resolve(outputDeviceSelection)
        return CoordinationMockLiveSession(resolution: resolution)
    }
}

private struct CoordinationStubMicChecker: MicrophonePermissionChecking {
    func checkStatus() -> MicrophonePermissionStatus { .authorized }
    func requestAccess() async -> MicrophonePermissionStatus { .authorized }
    var systemSettingsURL: URL? { nil }
}

private struct CoordinationStubInputCatalog: AudioInputDeviceCataloging {
    let devices: [AudioInputDevice]
    let defaultDevice: AudioInputDevice?
    func fetchInputDevices() throws -> [AudioInputDevice] { devices }
    func fetchDefaultInputDevice() throws -> AudioInputDevice? { defaultDevice }
}

private final class CoordinationMockMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let outputDeviceResolution: AudioOutputDeviceResolution
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = true
    let levelSnapshot: InputMonitorLevelSnapshot = .silent
    let latencyMetrics: InputMonitorLatencyMetrics? = nil

    init(
        inputDevice: AudioInputDevice,
        resolution: AudioOutputDeviceResolution,
        bufferSize: InputMonitorBufferSize
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = resolution.device
        self.outputDeviceResolution = resolution
        self.requestedBufferSize = bufferSize
        self.actualBufferFrameSize = bufferSize.rawValue
    }

    func teardown() {}
}

private final class CoordinationMockMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let catalog: MutableOutputDeviceCatalog
    private var _recordedOutputDeviceSelections: [AudioOutputDeviceSelection] = []

    var recordedOutputDeviceSelections: [AudioOutputDeviceSelection] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedOutputDeviceSelections
    }

    init(catalog: MutableOutputDeviceCatalog) {
        self.catalog = catalog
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
        lock.lock()
        _recordedOutputDeviceSelections.append(outputDeviceSelection)
        lock.unlock()
        let resolution = try catalog.resolve(outputDeviceSelection)
        return CoordinationMockMonitorSession(
            inputDevice: inputDevice,
            resolution: resolution,
            bufferSize: bufferSize
        )
    }
}
