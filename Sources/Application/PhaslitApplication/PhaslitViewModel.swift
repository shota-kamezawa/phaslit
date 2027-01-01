import AppKit
import Foundation
import Observation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import PhaslitLocalization

/// High-level operational status displayed in the main window.
package enum OperationalStatus: Equatable, Sendable {
    case stopped
    case active
    case bypassed
    case reconfiguring
    case paused

    package var label: String {
        switch self {
        case .stopped:
            return PhaslitL10n.string("status.stopped")
        case .active:
            return PhaslitL10n.string("status.active")
        case .bypassed:
            return PhaslitL10n.string("status.bypassed")
        case .reconfiguring:
            return PhaslitL10n.string("status.reconfiguring")
        case .paused:
            return PhaslitL10n.string("status.paused")
        }
    }
}

/// Main window state and real-time DSP parameter coordinator.
///
/// Delegates live capture discovery/control to `LiveCaptureController`, local file playback/looping
/// to `FilePlaybackController`, and preset management to `SpatialPresetController`. All parameter
/// mutations are sanitized via `SpatialParameters` and published lock-free to `SpatialParameterStore`
/// so the real-time audio IO thread picks them up without blocking.
@MainActor
@Observable
package final class PhaslitViewModel {
    package typealias ProcessListFetcher = @Sendable () throws -> [AudioProcess]
    package typealias ProcessListObserverStarter = @MainActor (@escaping @Sendable () -> Void) -> () -> Void
    package typealias URLOpener = @MainActor (URL) -> Bool

    package static let playbackPollingInterval: TimeInterval = 0.05
    package static let latencyPollingInterval: TimeInterval = 0.25
    package static let loopNudgeStep: TimeInterval = 0.1

    package private(set) var inputMode: AudioInputMode = .liveCapture
    package private(set) var outputDevices: [AudioOutputDevice] = []
    package private(set) var defaultOutputDevice: AudioOutputDevice?
    package private(set) var outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault
    package private(set) var statusNotice: String?
    package private(set) var errorMessage: String?
    package private(set) var errorRecoverySuggestion: String?
    package private(set) var parameters: SpatialParameters
    package private(set) var fftPreset: DSPFFTPreset
    package private(set) var latencyMetrics: AudioLatencyMetrics?
    package var visualizationMode: SpatialVisualizationMode = .map2D {
        didSet {
            syncSpectrumConsumerState()
            if !isInitializing && visualizationMode != oldValue {
                persistSettings()
            }
        }
    }
    package var isMenuBarResidentEnabled: Bool = false {
        didSet {
            if !isInitializing && isMenuBarResidentEnabled != oldValue {
                persistSettings()
                onResidencySettingsChanged?()
            }
        }
    }
    package var hideDockIconWhenWindowClosed: Bool = false {
        didSet {
            if !isInitializing && hideDockIconWhenWindowClosed != oldValue {
                persistSettings()
                onResidencySettingsChanged?()
            }
        }
    }
    package var isFrequencyFilterExpanded: Bool = true {
        didSet {
            if !isInitializing && isFrequencyFilterExpanded != oldValue {
                persistSettings()
            }
        }
    }
    package var checkForUpdatesOnLaunch: Bool = true {
        didSet {
            if !isInitializing && checkForUpdatesOnLaunch != oldValue {
                persistSettings()
            }
        }
    }
    package private(set) var updateStatus: AppUpdateStatus = .idle
    package private(set) var availableUpdate: AvailableAppUpdate?
    package private(set) var isUpdateNoticeDismissed: Bool = false
    package let currentAppVersionString: String
    package private(set) var isWindowVisible: Bool = true
    package private(set) var isVisualizationAttached: Bool = false

    package var visibleAvailableUpdateNotice: AvailableAppUpdate? {
        isUpdateNoticeDismissed ? nil : availableUpdate
    }

    package var isCheckingForUpdates: Bool {
        updateStatus == .checking
    }

    package var currentAppVersionDisplayString: String {
        currentAppVersionString.hasPrefix("v") ? currentAppVersionString : "v\(currentAppVersionString)"
    }

    package let parameterStore: SpatialParameterStore
    package let spectrumBuffer: SpatialSpectrumBuffer
    package let spectrumRenderCache: SpectrumRenderCache
    let liveCapture: LiveCaptureController
    let filePlayback: FilePlaybackController
    let presetController: SpatialPresetController
    package let inputMonitor: InputMonitorViewModel
    package let presetUIState = PresetUIState()
    package let filePlaybackUIState = FilePlaybackUIState()
    package let latencyUIState = LatencyBadgeUIState()

    @ObservationIgnored package var onResidencySettingsChanged: (@MainActor () -> Void)?

    private let coordinator: AudioInputCoordinator
    private let settingsStore: any SettingsPersisting
    private let outputDeviceCatalog: any AudioOutputDeviceCataloging
    private let outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory
    private let suddenTerminationGuard: SuddenTerminationGuard
    private let updateChecker: any AppUpdateChecking
    private let urlOpener: URLOpener
    @ObservationIgnored private let latencyTimer = PlaybackPositionTimer()
    @ObservationIgnored private var outputDeviceObserver: (any AudioOutputDeviceObserving)?
    @ObservationIgnored private var updateCheckTask: Task<Void, Never>?
    private var hasPerformedLaunchUpdateCheck: Bool = false
    private var pendingUserInitiatedUpdateFeedback: Bool = false
    private var lastHandledFallbackKey: OutputDeviceFallbackKey?
    private var isInitializing: Bool = true

    package convenience init(
        dspConfiguration: DSPConfiguration? = nil,
        initialParameters: SpatialParameters? = nil,
        settingsStore: any SettingsPersisting = UserDefaultsSettingsStore()
    ) {
        let persisted = settingsStore.load()
        let resolvedDSPConfiguration = dspConfiguration ?? persisted.fftPreset.configuration
        let resolvedInitial = initialParameters ?? persisted.parameters
        let store = SpatialParameterStore(initial: resolvedInitial)
        let spectrumBuffer = SpatialSpectrumBuffer()
        let engine = ProcessTapAudioEngine(
            dspConfiguration: resolvedDSPConfiguration,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer
        )
        let fileEngine = AudioFilePlaybackEngine(
            dspConfiguration: resolvedDSPConfiguration,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer
        )
        let inputMonitor = InputMonitorViewModel(
            engine: InputMonitorAudioEngine(bufferSize: persisted.inputMonitor.bufferSize),
            deviceObserverFactory: CoreAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { try? CoreAudioHAL.defaultOutputDevice() },
            initialSettings: persisted.inputMonitor
        )
        let appVersion =
            (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAppVersion = appVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.0"
        self.init(
            engine: engine,
            fileEngine: fileEngine,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer,
            settingsStore: settingsStore,
            restorePersistedParameters: initialParameters == nil,
            outputDeviceCatalog: CoreAudioOutputDeviceCatalog(),
            outputDeviceObserverFactory: CoreAudioOutputDeviceObserverFactory(),
            inputMonitor: inputMonitor,
            updateChecker: GitHubReleaseUpdateChecker(),
            currentAppVersionString: resolvedAppVersion
        )
    }

    package init(
        engine: ProcessTapAudioEngine,
        fileEngine: AudioFilePlaybackEngine? = nil,
        parameterStore: SpatialParameterStore,
        spectrumBuffer: SpatialSpectrumBuffer = SpatialSpectrumBuffer(),
        settingsStore: any SettingsPersisting = InMemorySettingsStore(),
        restorePersistedParameters: Bool = false,
        processFetcher: @escaping ProcessListFetcher = {
            try AudioProcessCatalog.fetchProcesses(
                metadataProvider: AppKitRunningApplicationMetadataProvider()
            )
        },
        observerStarter: @escaping ProcessListObserverStarter = PhaslitViewModel.defaultObserverStarter,
        permissionChecker: any AudioCapturePermissionChecking = CoreAudioCapturePermissionChecker(),
        urlOpener: @escaping URLOpener = { NSWorkspace.shared.open($0) },
        suddenTerminationController: any SuddenTerminationControlling = ProcessInfoSuddenTerminationController(),
        outputDeviceCatalog: any AudioOutputDeviceCataloging = EmptyAudioOutputDeviceCatalog(),
        outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory = NoOpAudioOutputDeviceObserverFactory(),
        inputMonitor: InputMonitorViewModel? = nil,
        updateChecker: any AppUpdateChecking = NoOpAppUpdateChecker(),
        currentAppVersionString: String = "0.10.0"
    ) {
        let persisted = settingsStore.load()
        let initialOutputSelection = AudioOutputDeviceSelection(deviceUID: persisted.selectedOutputDeviceUID)
        let resolvedParameters: SpatialParameters
        if restorePersistedParameters {
            resolvedParameters = persisted.parameters
            parameterStore.store(resolvedParameters)
        } else {
            resolvedParameters = parameterStore.load()
        }

        let resolvedFFTPreset: DSPFFTPreset
        if restorePersistedParameters {
            resolvedFFTPreset = persisted.fftPreset
        } else {
            resolvedFFTPreset = engine.dspConfiguration.preset ?? persisted.fftPreset
        }

        let resolvedFileEngine =
            fileEngine
            ?? AudioFilePlaybackEngine(
                dspConfiguration: resolvedFFTPreset.configuration,
                parameterStore: parameterStore,
                spectrumBuffer: spectrumBuffer,
                outputDeviceSelection: initialOutputSelection
            )
        let coordinator = AudioInputCoordinator(
            liveEngine: engine,
            fileEngine: resolvedFileEngine,
            outputDeviceSelection: initialOutputSelection
        )
        coordinator.switchMode(to: persisted.inputMode)
        if restorePersistedParameters {
            try? coordinator.updateDSPConfiguration(resolvedFFTPreset.configuration)
        }

        let liveCapture = LiveCaptureController(
            coordinator: coordinator,
            persistedSelectedSource: persisted.selectedSource,
            processFetcher: processFetcher,
            observerStarter: observerStarter,
            permissionChecker: permissionChecker,
            urlOpener: urlOpener
        )
        let filePlayback = FilePlaybackController(
            coordinator: coordinator,
            pollingInterval: Self.playbackPollingInterval
        )
        let presetController = SpatialPresetController(
            userPresets: persisted.userPresets,
            persistedSelectedPresetID: persisted.selectedPresetID,
            resolvedParameters: resolvedParameters
        )
        let resolvedInputMonitor =
            inputMonitor
            ?? InputMonitorViewModel(
                engine: InputMonitorAudioEngine(
                    bufferSize: persisted.inputMonitor.bufferSize,
                    outputDeviceSelection: initialOutputSelection
                ),
                deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
                outputDeviceProvider: { nil },
                urlOpener: urlOpener,
                initialSettings: persisted.inputMonitor
            )

        self.coordinator = coordinator
        self.inputMode = persisted.inputMode
        self.outputDeviceSelection = initialOutputSelection
        self.parameterStore = parameterStore
        self.spectrumBuffer = spectrumBuffer
        self.spectrumRenderCache = SpectrumRenderCache(configuration: spectrumBuffer.configuration)
        self.liveCapture = liveCapture
        self.filePlayback = filePlayback
        self.presetController = presetController
        self.inputMonitor = resolvedInputMonitor
        self.settingsStore = settingsStore
        self.outputDeviceCatalog = outputDeviceCatalog
        self.outputDeviceObserverFactory = outputDeviceObserverFactory
        self.parameters = resolvedParameters
        self.fftPreset = resolvedFFTPreset
        self.latencyMetrics = coordinator.currentLatencyMetrics
        self.visualizationMode = persisted.visualizationMode
        self.isMenuBarResidentEnabled = persisted.menuBarResidentEnabled
        self.hideDockIconWhenWindowClosed = persisted.hideDockIconWhenWindowClosed
        self.isFrequencyFilterExpanded = persisted.isFrequencyFilterExpanded
        self.checkForUpdatesOnLaunch = persisted.checkForUpdatesOnLaunch
        self.currentAppVersionString = currentAppVersionString
        self.updateChecker = updateChecker
        self.urlOpener = urlOpener
        self.suddenTerminationGuard = SuddenTerminationGuard(controller: suddenTerminationController)
        self.isInitializing = false

        bindSubControllers()
        resolvedInputMonitor.setOutputDeviceSelection(initialOutputSelection)
        refreshOutputDevices()
        updateLatencyTimer()
        syncEngineSideEffects()

        engine.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleEngineEvent(event)
            }
        }
        resolvedFileEngine.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleFileEvent(event)
            }
        }
    }

    // MARK: - Derived Status

    package var isRunning: Bool {
        inputMode == .liveCapture ? engineState.isRunning : filePlaybackState.isPlaying
    }

    package var isReconfiguring: Bool {
        inputMode == .liveCapture && engineState.isReconfiguring
    }

    package var isActive: Bool {
        inputMode == .liveCapture ? engineState.isActive : filePlaybackState.isPlaying
    }

    package var isSpectrumRenderingActive: Bool {
        isRunning && visualizationMode == .map2D && isWindowVisible && isVisualizationAttached
    }

    package func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else {
            return
        }
        isWindowVisible = visible
        syncSpectrumConsumerState()
        inputMonitor.setWindowVisible(visible)
    }

    package func setVisualizationAttached(_ attached: Bool) {
        guard isVisualizationAttached != attached else {
            return
        }
        isVisualizationAttached = attached
        syncSpectrumConsumerState()
    }

    package var shouldShowPermissionGuidance: Bool {
        inputMode == .liveCapture && permissionStatus == .denied
    }

    package var operationalStatus: OperationalStatus {
        switch inputMode {
        case .liveCapture:
            switch engineState {
            case .stopped:
                return .stopped
            case .reconfiguring:
                return .reconfiguring
            case .running:
                return parameters.bypass ? .bypassed : .active
            }
        case .filePlayback:
            switch filePlaybackState {
            case .idle, .stopped:
                return .stopped
            case .paused:
                return .paused
            case .playing:
                return parameters.bypass ? .bypassed : .active
            }
        }
    }

    package var menuBarIconPresentation: MenuBarIconPresentation {
        MenuBarIconPresentation(status: operationalStatus)
    }

    package var menuBarSourceSummary: String {
        switch inputMode {
        case .liveCapture:
            return activeSourceName ?? selectedSource.displayName
        case .filePlayback:
            return loadedAudioFile?.fileName ?? PhaslitL10n.string("filePlayback.noFileSelected")
        }
    }

    package var activeOutputDevice: AudioOutputDevice? {
        switch inputMode {
        case .liveCapture:
            return liveCapture.activeOutputDevice
        case .filePlayback:
            return filePlayback.activeOutputDevice
        }
    }

    /// Output device currently resolved for `outputDeviceSelection` (selected explicit device or current system default).
    package var resolvedSelectedOutputDevice: AudioOutputDevice? {
        switch outputDeviceSelection {
        case .systemDefault:
            return defaultOutputDevice ?? outputDevices.first(where: \.isDefault)
        case .device(let uid):
            if let matched = outputDevices.first(where: { $0.uid == uid }) {
                return matched
            }
            return defaultOutputDevice ?? outputDevices.first(where: \.isDefault)
        }
    }

    /// Active running engine output device, or the resolved selected/default output device while stopped.
    package var effectiveOutputDevice: AudioOutputDevice? {
        activeOutputDevice ?? resolvedSelectedOutputDevice
    }

    package var activeOutputDeviceName: String? {
        activeOutputDevice?.name
    }

    package var activeOutputSampleRateText: String? {
        guard let outputDevice = activeOutputDevice, outputDevice.sampleRate > 0 else {
            return nil
        }
        return PhaslitFormatting.formatSampleRate(outputDevice.sampleRate)
    }

    package var selectedFFTPreset: DSPFFTPreset {
        get { fftPreset }
        set { selectFFTPreset(newValue) }
    }

    package var compactLatencyText: String? {
        latencyMetrics.map { PhaslitFormatting.formatCompactLatency($0) }
    }

    package var latencyBreakdownText: String? {
        latencyMetrics.map { PhaslitFormatting.formatLatencyBreakdown($0) }
    }

    package var fftPresetHelpText: String {
        let sampleRate =
            activeOutputDevice?.sampleRate
            ?? loadedAudioFile?.sampleRate
            ?? StereoSTFTPipeline.defaultSampleRate
        let resolvedRate = sampleRate > 0 ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        return PhaslitFormatting.formatFFTPresetHelp(preset: fftPreset, sampleRate: resolvedRate)
    }

    package var isLatencyTimerActive: Bool {
        latencyTimer.isActive
    }

    package var activeSourceName: String? {
        switch inputMode {
        case .liveCapture:
            return liveCapture.activeSourceName
        case .filePlayback:
            return filePlayback.activeSourceName
        }
    }

    // MARK: - Real-Time DSP Parameters

    package var pan: Float {
        get { parameters.pan }
        set { updateParameters { $0.pan = newValue } }
    }

    package var width: Float {
        get { parameters.width }
        set { updateParameters { $0.width = newValue } }
    }

    package var depth: Float {
        get { parameters.depth }
        set { updateParameters { $0.depth = newValue } }
    }

    package var makeupGainDb: Float {
        get { parameters.makeupGainDb }
        set { updateParameters { $0.makeupGainDb = newValue } }
    }

    package var mode: SpatialIsolationMode {
        get { parameters.mode }
        set { updateParameters { $0.mode = newValue } }
    }

    package var axis: SpatialSlitAxis {
        get { parameters.axis }
        set { updateParameters { $0.axis = newValue } }
    }

    package var monoMonitor: Bool {
        get { parameters.monoMonitor }
        set { updateParameters { $0.monoMonitor = newValue } }
    }

    package var bypass: Bool {
        get { parameters.bypass }
        set { updateParameters { $0.bypass = newValue } }
    }

    package var hpfEnabled: Bool {
        get { parameters.hpfEnabled }
        set { updateParameters { $0.hpfEnabled = newValue } }
    }

    package var hpfFrequencyHz: Float {
        get { parameters.hpfFrequencyHz }
        set { updateParameters { $0.hpfFrequencyHz = newValue } }
    }

    package var lpfEnabled: Bool {
        get { parameters.lpfEnabled }
        set { updateParameters { $0.lpfEnabled = newValue } }
    }

    package var lpfFrequencyHz: Float {
        get { parameters.lpfFrequencyHz }
        set { updateParameters { $0.lpfFrequencyHz = newValue } }
    }

    package var hpfSliderValue: Double {
        get { PhaslitFormatting.frequencyToNormalizedSlider(parameters.hpfFrequencyHz) }
        set {
            let frequency = PhaslitFormatting.normalizedSliderToFrequency(newValue)
            updateParameters { params in
                params.hpfFrequencyHz = frequency
                params.hpfEnabled = true
            }
        }
    }

    package var lpfSliderValue: Double {
        get { PhaslitFormatting.frequencyToNormalizedSlider(parameters.lpfFrequencyHz) }
        set {
            let frequency = PhaslitFormatting.normalizedSliderToFrequency(newValue)
            updateParameters { params in
                params.lpfFrequencyHz = frequency
                params.lpfEnabled = true
            }
        }
    }

    package var isPanCentered: Bool {
        abs(parameters.pan) < PhaslitFormatting.centerSnapTolerance
    }

    package var isMakeupGainDefault: Bool {
        abs(parameters.makeupGainDb - SpatialParameters.defaultMakeupGainDb)
            < PhaslitFormatting.makeupGainDefaultTolerance
    }

    package var isFilterDefault: Bool {
        !parameters.hpfEnabled
            && !parameters.lpfEnabled
            && abs(parameters.hpfFrequencyHz - SpatialParameters.defaultHPFFrequencyHz) < 0.5
            && abs(parameters.lpfFrequencyHz - SpatialParameters.defaultLPFFrequencyHz) < 0.5
    }

    package var formattedPan: String {
        PhaslitFormatting.formatPan(parameters.pan)
    }

    package var slitPositionLabel: String {
        PhaslitFormatting.slitPositionParameterLabel(for: parameters.axis)
    }

    package var formattedSlitPosition: String {
        PhaslitFormatting.formatPosition(parameters.pan, axis: parameters.axis)
    }

    package var slitPositionResetTitle: String {
        PhaslitFormatting.slitPositionResetTitle(for: parameters.axis)
    }

    package var slitPositionResetHelp: String {
        PhaslitFormatting.slitPositionResetHelp(for: parameters.axis)
    }

    package var formattedWidth: String {
        PhaslitFormatting.formatWidth(parameters.width)
    }

    package var formattedDepth: String {
        PhaslitFormatting.formatDepth(parameters.depth)
    }

    package var formattedMakeupGain: String {
        PhaslitFormatting.formatMakeupGain(parameters.makeupGainDb)
    }

    package var formattedHPFFrequency: String {
        PhaslitFormatting.formatFrequency(parameters.hpfFrequencyHz)
    }

    package var formattedLPFFrequency: String {
        PhaslitFormatting.formatFrequency(parameters.lpfFrequencyHz)
    }

    package var isFrequencyFilterActive: Bool {
        parameters.hpfEnabled || parameters.lpfEnabled
    }

    package var frequencyFilterSummary: String {
        PhaslitFormatting.formatFrequencyFilterSummary(parameters: parameters)
    }

    package func resetPan() {
        pan = SpatialParameters.defaultPan
    }

    package func resetMakeupGain() {
        makeupGainDb = SpatialParameters.defaultMakeupGainDb
    }

    package func resetFilters() {
        updateParameters { params in
            params.hpfEnabled = false
            params.hpfFrequencyHz = SpatialParameters.defaultHPFFrequencyHz
            params.lpfEnabled = false
            params.lpfFrequencyHz = SpatialParameters.defaultLPFFrequencyHz
        }
    }

    package func toggleBypass() {
        bypass.toggle()
    }

    /// Toggles the primary transport action for the active input mode
    /// (live capture start/stop, or file playback play/pause when a file is loaded).
    @discardableResult
    package func togglePrimaryTransport() -> Bool {
        switch inputMode {
        case .liveCapture:
            toggleCapture()
            return true
        case .filePlayback:
            guard hasLoadedAudioFile else {
                return false
            }
            toggleFilePlayback()
            return true
        }
    }

    // MARK: - Output Device Selection & Observation

    package func startObservingOutputDevices() {
        refreshOutputDevices()
        guard outputDeviceObserver == nil else {
            return
        }
        let observer = outputDeviceObserverFactory.makeObserver { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshOutputDevices()
            }
        }
        observer.start()
        outputDeviceObserver = observer
    }

    package func stopObservingOutputDevices() {
        outputDeviceObserver?.stop()
        outputDeviceObserver = nil
    }

    /// Refreshes available output devices and reconciles explicit selections against connected hardware.
    package func refreshOutputDevices() {
        do {
            let fetched = try outputDeviceCatalog.fetchOutputDevices()
            let fetchedDefault =
                try outputDeviceCatalog.fetchDefaultOutputDevice()
                ?? fetched.first(where: \.isDefault)
            outputDevices = fetched
            defaultOutputDevice = fetchedDefault

            if case .device(let pinnedUID) = outputDeviceSelection {
                if fetched.contains(where: { $0.uid == pinnedUID }) {
                    inputMonitor.updateResolvedOutputDevice(resolvedSelectedOutputDevice)
                } else if !fetched.isEmpty || fetchedDefault != nil {
                    if let fallbackDevice = fetchedDefault {
                        handleOutputDeviceFallback(
                            unavailableDeviceUID: pinnedUID,
                            fallbackDevice: fallbackDevice
                        )
                    } else {
                        outputDeviceSelection = .systemDefault
                        coordinator.setOutputDeviceSelection(.systemDefault)
                        inputMonitor.setOutputDeviceSelection(.systemDefault, resolvedOutputDevice: nil)
                        persistSettings()
                    }
                }
            } else if !fetched.isEmpty || fetchedDefault != nil {
                inputMonitor.updateResolvedOutputDevice(resolvedSelectedOutputDevice)
            }
        } catch {
            presentError(error)
        }
    }

    /// Updates the shared output device selection across live capture, file playback, and input monitor.
    package func selectOutputDevice(_ selection: AudioOutputDeviceSelection) {
        let normalized = AudioOutputDeviceSelection(deviceUID: selection.deviceUID)
        guard normalized != outputDeviceSelection else {
            return
        }
        lastHandledFallbackKey = nil
        clearFeedback()
        outputDeviceSelection = normalized
        let resolvedDevice = resolvedSelectedOutputDevice
        coordinator.setOutputDeviceSelection(normalized)
        inputMonitor.setOutputDeviceSelection(normalized, resolvedOutputDevice: resolvedDevice)
        persistSettings()
    }

    /// Synchronizes an engine-reported or catalog-detected unplug fallback to system default across all 3 engines.
    package func handleOutputDeviceFallback(
        unavailableDeviceUID: String?,
        fallbackDevice: AudioOutputDevice
    ) {
        let key = OutputDeviceFallbackKey(
            unavailableDeviceUID: unavailableDeviceUID,
            fallbackDeviceUID: fallbackDevice.uid
        )
        let alreadyHandled =
            lastHandledFallbackKey == key
            || (outputDeviceSelection.isSystemDefault
                && lastHandledFallbackKey?.fallbackDeviceUID == fallbackDevice.uid)
        lastHandledFallbackKey = key

        let selectionChanged = outputDeviceSelection != .systemDefault
        outputDeviceSelection = .systemDefault
        defaultOutputDevice = fallbackDevice
        coordinator.setOutputDeviceSelection(.systemDefault)
        inputMonitor.setOutputDeviceSelection(.systemDefault, resolvedOutputDevice: fallbackDevice)
        inputMonitor.updateResolvedOutputDevice(fallbackDevice)

        if selectionChanged {
            persistSettings()
        }

        guard !alreadyHandled else {
            return
        }
        clearError()
        statusNotice = PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: fallbackDevice)
    }

    // MARK: - App Lifecycle, Input Mode & DSP Configuration

    package func handleApplicationDidBecomeActive() {
        liveCapture.refreshPermissionStatus()
        liveCapture.refreshProcesses()
        refreshOutputDevices()
        inputMonitor.handleApplicationDidBecomeActive()
    }

    /// Switches the STFT FFT / hop size preset, reinitializing any active engine safely and persisting the choice.
    package func selectFFTPreset(_ preset: DSPFFTPreset) {
        guard preset != fftPreset else {
            return
        }
        clearError()
        do {
            try coordinator.updateDSPConfiguration(preset.configuration)
            fftPreset = preset
            persistSettings()
        } catch {
            presentError(error)
        }
        refreshInputState()
    }

    package func selectInputMode(_ mode: AudioInputMode) {
        guard mode != inputMode else {
            return
        }
        clearFeedback()
        coordinator.switchMode(to: mode)
        refreshInputState()
    }

    /// Refreshes `latencyMetrics` from the active engine.
    package func pollLatencyMetrics() {
        let next = coordinator.currentLatencyMetrics
        if latencyMetrics != next {
            latencyMetrics = next
        }
    }

    package func dismissError() {
        clearError()
    }

    package func dismissStatusNotice() {
        statusNotice = nil
    }

    // MARK: - Stable Release Update Check

    /// Runs an automatic background check once on launch when enabled in Settings.
    package func performLaunchUpdateCheckIfNeeded() {
        guard checkForUpdatesOnLaunch, !hasPerformedLaunchUpdateCheck else {
            return
        }
        hasPerformedLaunchUpdateCheck = true
        checkForUpdates(isUserInitiated: false)
    }

    /// Checks GitHub Releases for a newer stable release.
    ///
    /// Automatic launch checks fail silently; manual checks report up-to-date status and errors.
    package func checkForUpdates(isUserInitiated: Bool = true) {
        if updateCheckTask != nil {
            if isUserInitiated {
                pendingUserInitiatedUpdateFeedback = true
            }
            return
        }

        pendingUserInitiatedUpdateFeedback = isUserInitiated
        updateStatus = .checking
        let checker = updateChecker
        let versionString = currentAppVersionString

        updateCheckTask = Task { @MainActor [weak self] in
            do {
                let result = try await checker.checkForUpdates(currentVersionString: versionString)
                guard let self, !Task.isCancelled else {
                    return
                }
                let shouldShowFeedback = self.pendingUserInitiatedUpdateFeedback
                self.pendingUserInitiatedUpdateFeedback = false
                self.updateCheckTask = nil

                switch result {
                case .updateAvailable(let update):
                    self.availableUpdate = update
                    self.updateStatus = .updateAvailable(update)
                    self.isUpdateNoticeDismissed = false
                case .upToDate(let current):
                    self.availableUpdate = nil
                    self.updateStatus = .upToDate(version: current)
                    if shouldShowFeedback {
                        self.clearError()
                        self.statusNotice = PhaslitL10n.format("update.notice.upToDate", current.tagString)
                    }
                }
            } catch is CancellationError {
                guard let self else {
                    return
                }
                self.pendingUserInitiatedUpdateFeedback = false
                self.updateCheckTask = nil
                self.updateStatus = self.availableUpdate.map { .updateAvailable($0) } ?? .idle
            } catch {
                guard let self, !Task.isCancelled else {
                    return
                }
                let shouldShowFeedback = self.pendingUserInitiatedUpdateFeedback
                self.pendingUserInitiatedUpdateFeedback = false
                self.updateCheckTask = nil

                if shouldShowFeedback {
                    let message = error.localizedDescription
                    self.updateStatus = .failed(message: message)
                    self.presentError(error)
                } else {
                    self.updateStatus = self.availableUpdate.map { .updateAvailable($0) } ?? .idle
                }
            }
        }
    }

    /// Opens the validated GitHub release page for the currently available stable update.
    package func openAvailableUpdateReleasePage() {
        guard let update = availableUpdate else {
            return
        }
        guard urlOpener(update.releasePageURL) else {
            errorMessage = PhaslitL10n.string("error.update.openPageFailed")
            errorRecoverySuggestion = PhaslitL10n.format(
                "error.update.recovery.openPageManually",
                update.releasePageURL.absoluteString
            )
            return
        }
    }

    /// Hides the floating update notice banner while keeping the update accessible from menus and Settings.
    package func dismissUpdateNotice() {
        isUpdateNoticeDismissed = true
    }

    /// Synchronously stops capture and observers during application termination so no tap remains muted.
    package func shutdown() {
        updateCheckTask?.cancel()
        updateCheckTask = nil
        pendingUserInitiatedUpdateFeedback = false
        latencyTimer.stop()
        stopObservingProcesses()
        stopObservingOutputDevices()
        coordinator.shutdown()
        inputMonitor.shutdown()
        liveCapture.shutdown()
        filePlayback.shutdown()
        latencyMetrics = nil
        syncEngineSideEffects()
    }

    // MARK: - Internal Coordination Helpers

    package func applyResolvedPresetParameters(_ next: SpatialParameters) {
        parameters = next
        parameterStore.store(next)
        persistSettings()
    }

    package func persistSettings() {
        let snapshot = PersistedAppSettings(
            schemaVersion: PersistedAppSettings.currentSchemaVersion,
            parameters: parameters,
            selectedSource: liveCapture.persistedSelectedSource,
            visualizationMode: visualizationMode,
            selectedPresetID: presetController.selectedPresetID,
            userPresets: presetController.userPresets,
            menuBarResidentEnabled: isMenuBarResidentEnabled,
            hideDockIconWhenWindowClosed: hideDockIconWhenWindowClosed,
            inputMode: inputMode,
            isFrequencyFilterExpanded: isFrequencyFilterExpanded,
            fftPreset: fftPreset,
            inputMonitor: inputMonitor.persistedSettings,
            selectedOutputDeviceUID: outputDeviceSelection.deviceUID,
            checkForUpdatesOnLaunch: checkForUpdatesOnLaunch
        )
        settingsStore.save(snapshot)
    }

    // MARK: - Private Helpers

    private struct OutputDeviceFallbackKey: Equatable {
        let unavailableDeviceUID: String?
        let fallbackDeviceUID: String
    }

    private func shouldSuppressOutputReconfiguredNotice(for outputDevice: AudioOutputDevice) -> Bool {
        outputDeviceSelection.isSystemDefault
            && lastHandledFallbackKey?.fallbackDeviceUID == outputDevice.uid
    }

    private func bindSubControllers() {
        liveCapture.onPrepareStart = { [weak self] in
            guard let self else {
                return
            }
            // Ensure the latest UI parameters are visible to the newly created session immediately.
            parameterStore.store(parameters)
        }
        liveCapture.onClearFeedback = { [weak self] in
            self?.clearFeedback()
        }
        liveCapture.onClearError = { [weak self] in
            self?.clearError()
        }
        liveCapture.onStatusNotice = { [weak self] notice in
            self?.statusNotice = notice
        }
        liveCapture.onOutputDeviceFallback = { [weak self] unavailableDeviceUID, fallbackDevice in
            self?.handleOutputDeviceFallback(
                unavailableDeviceUID: unavailableDeviceUID,
                fallbackDevice: fallbackDevice
            )
        }
        liveCapture.onOutputDeviceReconfigured = { [weak self] reason, outputDevice in
            guard let self, !self.shouldSuppressOutputReconfiguredNotice(for: outputDevice) else {
                return
            }
            self.statusNotice = PhaslitFormatting.formatReconfiguredNotice(
                reason: reason,
                outputDevice: outputDevice
            )
        }
        liveCapture.onPresentError = { [weak self] error in
            self?.presentError(error)
        }
        liveCapture.onPresentRawError = { [weak self] message, suggestion in
            self?.errorMessage = message
            self?.errorRecoverySuggestion = suggestion
        }
        liveCapture.onPersistSettings = { [weak self] in
            self?.persistSettings()
        }
        liveCapture.onStateDidChange = { [weak self] in
            self?.refreshInputState()
        }
        liveCapture.onPitchTransposeDidChange = { [weak self] in
            self?.pollLatencyMetrics()
        }
        liveCapture.onEngineEventProcessed = { [weak self] in
            guard let self else {
                return
            }
            pollLatencyMetrics()
            updateLatencyTimer()
            syncEngineSideEffects()
        }

        filePlayback.onPreparePlayback = { [weak self] in
            guard let self else {
                return
            }
            parameterStore.store(parameters)
        }
        filePlayback.onClearFeedback = { [weak self] in
            self?.clearFeedback()
        }
        filePlayback.onClearError = { [weak self] in
            self?.clearError()
        }
        filePlayback.onStatusNotice = { [weak self] notice in
            self?.statusNotice = notice
        }
        filePlayback.onOutputDeviceFallback = { [weak self] unavailableDeviceUID, fallbackDevice in
            self?.handleOutputDeviceFallback(
                unavailableDeviceUID: unavailableDeviceUID,
                fallbackDevice: fallbackDevice
            )
        }
        filePlayback.onOutputDeviceReconfigured = { [weak self] outputDevice in
            guard let self, !self.shouldSuppressOutputReconfiguredNotice(for: outputDevice) else {
                return
            }
            self.statusNotice = PhaslitFormatting.formatReconfiguredNotice(
                reason: .defaultOutputDeviceChanged,
                outputDevice: outputDevice
            )
        }
        filePlayback.onPresentError = { [weak self] error in
            self?.presentError(error)
        }
        filePlayback.onStateDidChange = { [weak self] in
            self?.refreshInputState()
        }
        filePlayback.onPlaybackRateDidChange = { [weak self] in
            self?.pollLatencyMetrics()
        }
        filePlayback.onPitchTransposeDidChange = { [weak self] in
            self?.pollLatencyMetrics()
        }

        inputMonitor.onSettingsChanged = { [weak self] _ in
            self?.persistSettings()
        }
        inputMonitor.onActiveStateChanged = { [weak self] in
            self?.syncEngineSideEffects()
        }
        inputMonitor.onOutputDeviceFallback = { [weak self] unavailableDeviceUID, fallbackDevice in
            self?.handleOutputDeviceFallback(
                unavailableDeviceUID: unavailableDeviceUID,
                fallbackDevice: fallbackDevice
            )
        }
        inputMonitor.shouldSuppressOutputReconfiguredNotice = { [weak self] reason, outputDevice in
            guard let self else {
                return false
            }
            switch reason {
            case .defaultOutputDeviceChanged, .outputDeviceSelectionChanged, .outputDeviceDisconnected:
                return self.shouldSuppressOutputReconfiguredNotice(for: outputDevice)
            case .inputSampleRateChanged,
                .outputSampleRateChanged,
                .inputStreamConfigurationChanged,
                .outputStreamConfigurationChanged:
                return false
            }
        }
        inputMonitor.resolvedOutputDeviceProvider = { [weak self] in
            self?.resolvedSelectedOutputDevice
        }
    }

    /// Re-reads authoritative engine state after a user action or asynchronous event.
    private func refreshInputState() {
        let previousMode = inputMode
        inputMode = coordinator.mode
        liveCapture.syncEngineState()
        filePlayback.syncWithEngine(isFileMode: inputMode == .filePlayback)
        pollLatencyMetrics()
        updateLatencyTimer()
        syncEngineSideEffects()
        if inputMode != previousMode {
            persistSettings()
        }
    }

    private func updateLatencyTimer() {
        if isRunning {
            latencyTimer.start(interval: Self.latencyPollingInterval) { [weak self] in
                self?.pollLatencyMetrics()
            }
        } else {
            latencyTimer.stop()
        }
    }

    private func clearError() {
        errorMessage = nil
        errorRecoverySuggestion = nil
    }

    private func clearFeedback() {
        clearError()
        statusNotice = nil
    }

    private func presentError(_ error: any Error) {
        if let captureError = error as? AudioCaptureError {
            if captureError.isLikelyPermissionError {
                liveCapture.markPermissionDenied()
            }
            errorMessage = captureError.localizedDescription
            errorRecoverySuggestion = captureError.recoverySuggestion
        } else {
            errorMessage = error.localizedDescription
            errorRecoverySuggestion = (error as? any LocalizedError)?.recoverySuggestion
        }
    }

    private func syncEngineSideEffects() {
        syncSpectrumConsumerState()
        suddenTerminationGuard.setProtected(engineState.isActive || inputMonitor.isActive)
    }

    private func syncSpectrumConsumerState() {
        spectrumBuffer.setConsumerActive(isSpectrumRenderingActive)
    }

    private func updateParameters(_ transform: (inout SpatialParameters) -> Void) {
        var next = parameters
        transform(&next)
        guard next != parameters else {
            return
        }
        parameters = next
        parameterStore.store(next)
        presetController.reconcileSelection(for: next)
        persistSettings()
    }

    private static func defaultObserverStarter(
        onChange: @escaping @Sendable () -> Void
    ) -> () -> Void {
        let observer = AudioProcessListObserver(onChange: onChange)
        observer.start()
        return {
            observer.stop()
        }
    }
}

/// No-op output device catalog used by default in isolated unit tests.
private struct EmptyAudioOutputDeviceCatalog: AudioOutputDeviceCataloging {
    func fetchOutputDevices() throws -> [AudioOutputDevice] {
        []
    }

    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
        nil
    }
}
