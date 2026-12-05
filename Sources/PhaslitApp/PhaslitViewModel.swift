import AppKit
import Foundation
import Observation
import PhaslitAudio
import PhaslitDSP

/// High-level operational status displayed in the main window.
enum OperationalStatus: Equatable, Sendable {
    case stopped
    case active
    case bypassed
    case reconfiguring
    case paused

    var label: String {
        switch self {
        case .stopped:
            return "停止中"
        case .active:
            return "稼働中"
        case .bypassed:
            return "バイパス中"
        case .reconfiguring:
            return "再接続中…"
        case .paused:
            return "一時停止"
        }
    }
}

/// Repeating main-run-loop timer that invalidates itself when released.
final class PlaybackPositionTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    deinit {
        stop()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    /// Schedules `handler` on the main run loop (including event-tracking modes) unless already running.
    func start(interval: TimeInterval, handler: @escaping @MainActor () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else {
            return
        }
        let newTimer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    func stop() {
        lock.lock()
        let current = timer
        timer = nil
        lock.unlock()
        current?.invalidate()
    }
}

/// Main window state and real-time DSP parameter coordinator.
///
/// All parameter mutations are sanitized via `SpatialParameters` and published lock-free
/// to `SpatialParameterStore` so the real-time audio IO thread picks them up without blocking.
@MainActor
@Observable
final class PhaslitViewModel {
    typealias ProcessListFetcher = @Sendable () throws -> [AudioProcess]
    typealias ProcessListObserverStarter = @MainActor (@escaping @Sendable () -> Void) -> () -> Void
    typealias URLOpener = @MainActor (URL) -> Bool

    private static let centerSnapTolerance: Float = 0.005
    static let playbackPollingInterval: TimeInterval = 0.05
    static let latencyPollingInterval: TimeInterval = 0.25
    static let loopNudgeStep: TimeInterval = 0.1

    private(set) var processes: [AudioProcess] = []
    private(set) var selectedSource: AudioCaptureSource = .systemAudio
    private(set) var engineState: AudioEngineState = .stopped
    private(set) var inputMode: AudioInputMode = .liveCapture
    private(set) var filePlaybackState: AudioFilePlaybackState = .idle
    private(set) var playbackCurrentTime: TimeInterval = 0
    private(set) var isSeeking: Bool = false
    private(set) var filePlaybackRate: Float = AudioFilePlaybackSpeed.defaultRate
    private(set) var loopState = AudioFileLoopState()
    private(set) var permissionStatus: AudioCapturePermissionStatus = .unknown
    private(set) var statusNotice: String?
    private(set) var errorMessage: String?
    private(set) var errorRecoverySuggestion: String?
    private(set) var parameters: SpatialParameters
    private(set) var presetLibrary: SpatialPresetLibrary
    private(set) var selectedPresetID: String?
    private(set) var fftPreset: DSPFFTPreset
    private(set) var latencyMetrics: AudioLatencyMetrics?
    var visualizationMode: SpatialVisualizationMode = .map2D {
        didSet {
            syncSpectrumConsumerState()
            if !isInitializing && visualizationMode != oldValue {
                persistSettings()
            }
        }
    }
    var isMenuBarResidentEnabled: Bool = false {
        didSet {
            if !isInitializing && isMenuBarResidentEnabled != oldValue {
                persistSettings()
                onResidencySettingsChanged?()
            }
        }
    }
    var hideDockIconWhenWindowClosed: Bool = false {
        didSet {
            if !isInitializing && hideDockIconWhenWindowClosed != oldValue {
                persistSettings()
                onResidencySettingsChanged?()
            }
        }
    }
    var isFrequencyFilterExpanded: Bool = true {
        didSet {
            if !isInitializing && isFrequencyFilterExpanded != oldValue {
                persistSettings()
            }
        }
    }
    private(set) var isWindowVisible: Bool = true
    private(set) var isVisualizationAttached: Bool = false

    let parameterStore: SpatialParameterStore
    let spectrumBuffer: SpatialSpectrumBuffer
    let spectrumRenderCache: SpectrumRenderCache
    let inputMonitor: InputMonitorViewModel
    let presetUIState = PresetUIState()
    let filePlaybackUIState = FilePlaybackUIState()
    let latencyUIState = LatencyBadgeUIState()

    @ObservationIgnored var onResidencySettingsChanged: (@MainActor () -> Void)?

    private let coordinator: AudioInputCoordinator
    private let settingsStore: any SettingsPersisting
    private let processFetcher: ProcessListFetcher
    private let observerStarter: ProcessListObserverStarter
    private let permissionChecker: any AudioCapturePermissionChecking
    private let urlOpener: URLOpener
    private let suddenTerminationGuard: SuddenTerminationGuard
    @ObservationIgnored private let positionTimer = PlaybackPositionTimer()
    @ObservationIgnored private let latencyTimer = PlaybackPositionTimer()
    private var stopObserver: (() -> Void)?
    private var persistedSelectedSource: PersistedAudioCaptureSource
    private var hasPendingSourceRestoration: Bool
    private var isInitializing: Bool = true

    convenience init(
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
        self.init(
            engine: engine,
            fileEngine: fileEngine,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer,
            settingsStore: settingsStore,
            restorePersistedParameters: initialParameters == nil,
            inputMonitor: inputMonitor
        )
    }

    init(
        engine: ProcessTapAudioEngine,
        fileEngine: AudioFilePlaybackEngine? = nil,
        parameterStore: SpatialParameterStore,
        spectrumBuffer: SpatialSpectrumBuffer = SpatialSpectrumBuffer(),
        settingsStore: any SettingsPersisting = InMemorySettingsStore(),
        restorePersistedParameters: Bool = false,
        processFetcher: @escaping ProcessListFetcher = { try AudioProcessCatalog.fetchProcesses() },
        observerStarter: @escaping ProcessListObserverStarter = PhaslitViewModel.defaultObserverStarter,
        permissionChecker: any AudioCapturePermissionChecking = CoreAudioCapturePermissionChecker(),
        urlOpener: @escaping URLOpener = { NSWorkspace.shared.open($0) },
        suddenTerminationController: any SuddenTerminationControlling = ProcessInfoSuddenTerminationController(),
        inputMonitor: InputMonitorViewModel? = nil
    ) {
        let persisted = settingsStore.load()
        let resolvedParameters: SpatialParameters
        if restorePersistedParameters {
            resolvedParameters = persisted.parameters
            parameterStore.store(resolvedParameters)
        } else {
            resolvedParameters = parameterStore.load()
        }
        let library = SpatialPresetLibrary(userPresets: persisted.userPresets)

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
                spectrumBuffer: spectrumBuffer
            )
        let coordinator = AudioInputCoordinator(liveEngine: engine, fileEngine: resolvedFileEngine)
        coordinator.switchMode(to: persisted.inputMode)
        if restorePersistedParameters {
            try? coordinator.updateDSPConfiguration(resolvedFFTPreset.configuration)
        }

        self.coordinator = coordinator
        self.inputMode = persisted.inputMode
        self.filePlaybackState = resolvedFileEngine.state
        self.filePlaybackRate = resolvedFileEngine.playbackRate
        self.parameterStore = parameterStore
        self.spectrumBuffer = spectrumBuffer
        self.spectrumRenderCache = SpectrumRenderCache(configuration: spectrumBuffer.configuration)
        let resolvedInputMonitor =
            inputMonitor
            ?? InputMonitorViewModel(
                engine: InputMonitorAudioEngine(bufferSize: persisted.inputMonitor.bufferSize),
                deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
                outputDeviceProvider: { nil },
                urlOpener: urlOpener,
                initialSettings: persisted.inputMonitor
            )
        self.inputMonitor = resolvedInputMonitor
        self.settingsStore = settingsStore
        self.parameters = resolvedParameters
        self.presetLibrary = library
        self.fftPreset = resolvedFFTPreset
        self.latencyMetrics = coordinator.currentLatencyMetrics
        if let persistedPresetID = persisted.selectedPresetID,
            let matchedPreset = library.preset(withID: persistedPresetID),
            matchedPreset.parameters.matchesAudioSettings(of: resolvedParameters)
        {
            self.selectedPresetID = persistedPresetID
        } else {
            self.selectedPresetID = nil
        }
        self.visualizationMode = persisted.visualizationMode
        self.isMenuBarResidentEnabled = persisted.menuBarResidentEnabled
        self.hideDockIconWhenWindowClosed = persisted.hideDockIconWhenWindowClosed
        self.isFrequencyFilterExpanded = persisted.isFrequencyFilterExpanded
        self.persistedSelectedSource = persisted.selectedSource
        self.hasPendingSourceRestoration = persisted.selectedSource != .systemAudio
        self.engineState = engine.state
        self.processFetcher = processFetcher
        self.observerStarter = observerStarter
        self.permissionChecker = permissionChecker
        self.urlOpener = urlOpener
        self.suddenTerminationGuard = SuddenTerminationGuard(controller: suddenTerminationController)
        self.permissionStatus = permissionChecker.checkStatus()
        self.isInitializing = false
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
        resolvedInputMonitor.onSettingsChanged = { [weak self] _ in
            self?.persistSettings()
        }
        resolvedInputMonitor.onActiveStateChanged = { [weak self] in
            self?.syncEngineSideEffects()
        }
    }

    private var engine: ProcessTapAudioEngine {
        coordinator.liveEngine
    }

    private var fileEngine: AudioFilePlaybackEngine {
        coordinator.fileEngine
    }

    // MARK: - Derived Status

    var isRunning: Bool {
        inputMode == .liveCapture ? engineState.isRunning : filePlaybackState.isPlaying
    }

    var isReconfiguring: Bool {
        inputMode == .liveCapture && engineState.isReconfiguring
    }

    var isActive: Bool {
        inputMode == .liveCapture ? engineState.isActive : filePlaybackState.isPlaying
    }

    var loadedAudioFile: AudioFileMetadata? {
        filePlaybackState.loadedFile
    }

    var playbackDuration: TimeInterval {
        loadedAudioFile?.duration ?? 0
    }

    var playbackRate: Float {
        get { filePlaybackRate }
        set { setPlaybackRate(newValue) }
    }

    var isPlaybackRateDefault: Bool {
        AudioFilePlaybackSpeed.isDefault(filePlaybackRate)
    }

    var formattedPlaybackRate: String {
        Self.formatPlaybackRate(filePlaybackRate)
    }

    var loopPointA: TimeInterval? {
        loopState.pointA
    }

    var loopPointB: TimeInterval? {
        loopState.pointB
    }

    var isLoopEnabled: Bool {
        loopState.isEnabled
    }

    var configuredLoopRange: AudioFileLoopRange? {
        guard loadedAudioFile != nil else {
            return nil
        }
        return loopState.configuredRange(fileDuration: playbackDuration)
    }

    var activeLoopRange: AudioFileLoopRange? {
        guard loadedAudioFile != nil else {
            return nil
        }
        return loopState.activeRange(fileDuration: playbackDuration)
    }

    var canToggleLoop: Bool {
        loadedAudioFile != nil && (loopState.isEnabled || configuredLoopRange != nil)
    }

    var isSpectrumRenderingActive: Bool {
        isRunning && visualizationMode == .map2D && isWindowVisible && isVisualizationAttached
    }

    func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else {
            return
        }
        isWindowVisible = visible
        syncSpectrumConsumerState()
        inputMonitor.setWindowVisible(visible)
    }

    func setVisualizationAttached(_ attached: Bool) {
        guard isVisualizationAttached != attached else {
            return
        }
        isVisualizationAttached = attached
        syncSpectrumConsumerState()
    }

    var shouldShowPermissionGuidance: Bool {
        inputMode == .liveCapture && permissionStatus == .denied
    }

    var operationalStatus: OperationalStatus {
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

    var menuBarIconPresentation: MenuBarIconPresentation {
        MenuBarIconPresentation(status: operationalStatus)
    }

    var menuBarSourceSummary: String {
        switch inputMode {
        case .liveCapture:
            return activeSourceName ?? selectedSource.displayName
        case .filePlayback:
            return loadedAudioFile?.fileName ?? "ファイル未選択"
        }
    }

    var menuBarPresetLabel: String {
        selectedPreset?.name ?? "カスタム"
    }

    var activeOutputDevice: AudioOutputDevice? {
        switch inputMode {
        case .liveCapture:
            switch engineState {
            case .stopped, .reconfiguring:
                return nil
            case .running(_, let outputDevice):
                return outputDevice
            }
        case .filePlayback:
            if case .playing(_, let outputDevice) = filePlaybackState {
                return outputDevice
            }
            return nil
        }
    }

    var activeOutputDeviceName: String? {
        activeOutputDevice?.name
    }

    var activeOutputSampleRateText: String? {
        guard let outputDevice = activeOutputDevice, outputDevice.sampleRate > 0 else {
            return nil
        }
        return Self.formatSampleRate(outputDevice.sampleRate)
    }

    var selectedFFTPreset: DSPFFTPreset {
        get { fftPreset }
        set { selectFFTPreset(newValue) }
    }

    var compactLatencyText: String? {
        latencyMetrics.map { Self.formatCompactLatency($0) }
    }

    var latencyBreakdownText: String? {
        latencyMetrics.map { Self.formatLatencyBreakdown($0) }
    }

    var fftPresetHelpText: String {
        let sampleRate =
            activeOutputDevice?.sampleRate
            ?? loadedAudioFile?.sampleRate
            ?? StereoSTFTPipeline.defaultSampleRate
        let resolvedRate = sampleRate > 0 ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        return Self.formatFFTPresetHelp(preset: fftPreset, sampleRate: resolvedRate)
    }

    var isLatencyTimerActive: Bool {
        latencyTimer.isActive
    }

    var activeSourceName: String? {
        switch inputMode {
        case .liveCapture:
            switch engineState {
            case .stopped:
                return nil
            case .running(let source, _), .reconfiguring(let source, _):
                return source.displayName
            }
        case .filePlayback:
            return filePlaybackState.isPlaying ? loadedAudioFile?.fileName : nil
        }
    }

    /// Returns the currently selected process if it is no longer present in `processes`
    /// so the source picker never loses its active selection tag.
    var orphanedSelectedProcess: AudioProcess? {
        guard case .process(let selected) = selectedSource else {
            return nil
        }
        if processes.contains(selected) {
            return nil
        }
        return selected
    }

    // MARK: - Real-Time DSP Parameters

    var pan: Float {
        get { parameters.pan }
        set { updateParameters { $0.pan = newValue } }
    }

    var width: Float {
        get { parameters.width }
        set { updateParameters { $0.width = newValue } }
    }

    var depth: Float {
        get { parameters.depth }
        set { updateParameters { $0.depth = newValue } }
    }

    var mode: SpatialIsolationMode {
        get { parameters.mode }
        set { updateParameters { $0.mode = newValue } }
    }

    var monoMonitor: Bool {
        get { parameters.monoMonitor }
        set { updateParameters { $0.monoMonitor = newValue } }
    }

    var bypass: Bool {
        get { parameters.bypass }
        set { updateParameters { $0.bypass = newValue } }
    }

    var hpfEnabled: Bool {
        get { parameters.hpfEnabled }
        set { updateParameters { $0.hpfEnabled = newValue } }
    }

    var hpfFrequencyHz: Float {
        get { parameters.hpfFrequencyHz }
        set { updateParameters { $0.hpfFrequencyHz = newValue } }
    }

    var lpfEnabled: Bool {
        get { parameters.lpfEnabled }
        set { updateParameters { $0.lpfEnabled = newValue } }
    }

    var lpfFrequencyHz: Float {
        get { parameters.lpfFrequencyHz }
        set { updateParameters { $0.lpfFrequencyHz = newValue } }
    }

    var hpfSliderValue: Double {
        get { Self.frequencyToNormalizedSlider(parameters.hpfFrequencyHz) }
        set { hpfFrequencyHz = Self.normalizedSliderToFrequency(newValue) }
    }

    var lpfSliderValue: Double {
        get { Self.frequencyToNormalizedSlider(parameters.lpfFrequencyHz) }
        set { lpfFrequencyHz = Self.normalizedSliderToFrequency(newValue) }
    }

    var isPanCentered: Bool {
        abs(parameters.pan) < Self.centerSnapTolerance
    }

    var isFilterDefault: Bool {
        !parameters.hpfEnabled
            && !parameters.lpfEnabled
            && abs(parameters.hpfFrequencyHz - SpatialParameters.defaultHPFFrequencyHz) < 0.5
            && abs(parameters.lpfFrequencyHz - SpatialParameters.defaultLPFFrequencyHz) < 0.5
    }

    var formattedPan: String {
        Self.formatPan(parameters.pan)
    }

    var formattedWidth: String {
        Self.formatWidth(parameters.width)
    }

    var formattedDepth: String {
        Self.formatDepth(parameters.depth)
    }

    var formattedHPFFrequency: String {
        Self.formatFrequency(parameters.hpfFrequencyHz)
    }

    var formattedLPFFrequency: String {
        Self.formatFrequency(parameters.lpfFrequencyHz)
    }

    var isFrequencyFilterActive: Bool {
        parameters.hpfEnabled || parameters.lpfEnabled
    }

    var frequencyFilterSummary: String {
        switch (parameters.hpfEnabled, parameters.lpfEnabled) {
        case (false, false):
            return "OFF"
        case (true, false):
            return "HPF \(formattedHPFFrequency)"
        case (false, true):
            return "LPF \(formattedLPFFrequency)"
        case (true, true):
            return "HPF \(formattedHPFFrequency) / LPF \(formattedLPFFrequency)"
        }
    }

    func resetPan() {
        pan = SpatialParameters.defaultPan
    }

    func resetFilters() {
        updateParameters { params in
            params.hpfEnabled = false
            params.hpfFrequencyHz = SpatialParameters.defaultHPFFrequencyHz
            params.lpfEnabled = false
            params.lpfFrequencyHz = SpatialParameters.defaultLPFFrequencyHz
        }
    }

    func toggleBypass() {
        bypass.toggle()
    }

    // MARK: - Presets

    var builtInPresets: [SpatialPreset] {
        presetLibrary.builtInPresets
    }

    var userPresets: [SpatialPreset] {
        presetLibrary.userPresets
    }

    var allPresets: [SpatialPreset] {
        presetLibrary.allPresets
    }

    var selectedPreset: SpatialPreset? {
        guard let selectedPresetID else {
            return nil
        }
        return presetLibrary.preset(withID: selectedPresetID)
    }

    var canModifySelectedPreset: Bool {
        selectedPreset?.isBuiltIn == false
    }

    @discardableResult
    func applyPreset(id: String) -> Bool {
        guard let preset = presetLibrary.preset(withID: id) else {
            return false
        }
        let next = parameters.applyingPresetParameters(preset.parameters)
        parameters = next
        parameterStore.store(next)
        selectedPresetID = preset.id
        persistSettings()
        return true
    }

    @discardableResult
    func saveCurrentAsPreset(name: String) throws(PresetValidationError) -> SpatialPreset {
        let created = try presetLibrary.addUserPreset(name: name, parameters: parameters)
        selectedPresetID = created.id
        persistSettings()
        return created
    }

    @discardableResult
    func overwriteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let updated = try presetLibrary.updateUserPresetParameters(id: id, parameters: parameters)
        selectedPresetID = updated.id
        persistSettings()
        return updated
    }

    @discardableResult
    func renameUserPreset(id: String, to newName: String) throws(PresetValidationError) -> SpatialPreset {
        let renamed = try presetLibrary.renameUserPreset(id: id, to: newName)
        persistSettings()
        return renamed
    }

    @discardableResult
    func deleteUserPreset(id: String) throws(PresetValidationError) -> SpatialPreset {
        let deleted = try presetLibrary.deleteUserPreset(id: id)
        if selectedPresetID == deleted.id {
            selectedPresetID = nil
        }
        persistSettings()
        return deleted
    }

    // MARK: - Permission & App Lifecycle

    func refreshPermissionStatus() {
        let checked = permissionChecker.checkStatus()
        switch checked {
        case .denied:
            permissionStatus = .denied
        case .granted:
            permissionStatus = .granted
        case .unknown:
            break
        }
    }

    func handleApplicationDidBecomeActive() {
        refreshPermissionStatus()
        refreshProcesses()
        inputMonitor.handleApplicationDidBecomeActive()
    }

    @discardableResult
    func openAudioCaptureSettings() -> Bool {
        guard let url = permissionChecker.systemSettingsURL, urlOpener(url) else {
            errorMessage = "システム設定を開けませんでした。"
            errorRecoverySuggestion =
                "システム設定の「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」を手動で開き、Phaslit を許可してください。"
            return false
        }
        return true
    }

    func retryAfterPermissionGrant() {
        refreshPermissionStatus()
        start()
    }

    // MARK: - Process Discovery & Capture Lifecycle

    func startObservingProcesses() {
        refreshPermissionStatus()
        refreshProcesses()
        inputMonitor.startObservingDevices()
        guard stopObserver == nil else {
            return
        }
        stopObserver = observerStarter { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshProcesses()
            }
        }
    }

    func stopObservingProcesses() {
        stopObserver?()
        stopObserver = nil
        inputMonitor.stopObservingDevices()
    }

    func refreshProcesses() {
        do {
            let fetched = try processFetcher()
            processes = fetched

            if hasPendingSourceRestoration {
                hasPendingSourceRestoration = false
                if !engineState.isActive, let restored = persistedSelectedSource.resolve(in: fetched) {
                    selectedSource = restored
                    return
                }
            }

            if case .process(let selected) = selectedSource {
                if let updated = fetched.first(where: { $0.id == selected.id }) {
                    selectedSource = .process(updated)
                } else if !engineState.isActive {
                    selectedSource = .systemAudio
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            errorRecoverySuggestion = (error as? any LocalizedError)?.recoverySuggestion
        }
    }

    func selectSource(_ source: AudioCaptureSource) {
        let previous = selectedSource
        selectedSource = source
        hasPendingSourceRestoration = false
        let nextPersistedSource = PersistedAudioCaptureSource(source: source)
        if persistedSelectedSource != nextPersistedSource {
            persistedSelectedSource = nextPersistedSource
            persistSettings()
        }
        if engineState.isActive, previous != source {
            start()
        }
    }

    func start() {
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil
        // Ensure the latest UI parameters are visible to the newly created session immediately.
        parameterStore.store(parameters)
        do {
            _ = try coordinator.startLiveCapture(source: selectedSource)
            engineState = engine.state
            permissionStatus = .granted
        } catch {
            engineState = engine.state
            presentError(error)
        }
        refreshInputState()
    }

    func stop() {
        statusNotice = nil
        coordinator.stopLiveCapture()
        engineState = engine.state
        refreshInputState()
    }

    func toggleCapture() {
        if engineState.isActive {
            stop()
        } else {
            start()
        }
    }

    /// Switches the STFT FFT / hop size preset, reinitializing any active engine safely and persisting the choice.
    func selectFFTPreset(_ preset: DSPFFTPreset) {
        guard preset != fftPreset else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        do {
            try coordinator.updateDSPConfiguration(preset.configuration)
            fftPreset = preset
            persistSettings()
        } catch {
            presentError(error)
        }
        refreshInputState()
    }

    // MARK: - Input Mode & File Playback

    func selectInputMode(_ mode: AudioInputMode) {
        guard mode != inputMode else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil
        coordinator.switchMode(to: mode)
        refreshInputState()
    }

    func loadAudioFile(at url: URL) {
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil
        do {
            try coordinator.loadAudioFile(at: url)
            isSeeking = false
            loopState.clear()
        } catch {
            presentError(error)
        }
        refreshInputState()
    }

    func playFile() {
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil
        parameterStore.store(parameters)
        do {
            try coordinator.playFile()
        } catch {
            presentError(error)
        }
        refreshInputState()
    }

    func pauseFile() {
        coordinator.pauseFile()
        refreshInputState()
    }

    func stopFile() {
        coordinator.stopFile()
        isSeeking = false
        refreshInputState()
    }

    func toggleFilePlayback() {
        if filePlaybackState.isPlaying {
            pauseFile()
        } else {
            playFile()
        }
    }

    func beginSeeking() {
        guard loadedAudioFile != nil else {
            return
        }
        isSeeking = true
    }

    func updateSeekingPreview(_ time: TimeInterval) {
        guard isSeeking else {
            return
        }
        playbackCurrentTime = clampedPlaybackTime(time)
    }

    func endSeeking(at time: TimeInterval) {
        isSeeking = false
        seekFile(to: time)
    }

    func seekFile(to time: TimeInterval) {
        guard loadedAudioFile != nil else {
            return
        }
        do {
            try coordinator.seekFile(to: clampedPlaybackTime(time))
        } catch {
            presentError(error)
        }
        refreshInputState()
    }

    // MARK: - Playback Speed & A-B Loop

    func setPlaybackRate(_ rate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(rate)
        coordinator.setFilePlaybackRate(clamped)
        filePlaybackRate = fileEngine.playbackRate
        pollLatencyMetrics()
    }

    func resetPlaybackRate() {
        setPlaybackRate(AudioFilePlaybackSpeed.defaultRate)
    }

    func stepPlaybackRate(by delta: Float) {
        setPlaybackRate(AudioFilePlaybackSpeed.stepped(filePlaybackRate, by: delta))
    }

    func setLoopPointA(at time: TimeInterval? = nil) {
        guard let file = loadedAudioFile else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        do {
            try next.setPointA(time ?? playbackCurrentTime, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            presentError(error)
        }
    }

    func setLoopPointB(at time: TimeInterval? = nil) {
        guard let file = loadedAudioFile else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        do {
            try next.setPointB(time ?? playbackCurrentTime, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            presentError(error)
        }
    }

    func nudgeLoopPointA(by delta: TimeInterval) {
        guard let file = loadedAudioFile, loopState.pointA != nil else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        do {
            try next.nudgePointA(by: delta, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            presentError(error)
        }
    }

    func nudgeLoopPointB(by delta: TimeInterval) {
        guard let file = loadedAudioFile, loopState.pointB != nil else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        do {
            try next.nudgePointB(by: delta, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            presentError(error)
        }
    }

    func setLoopEnabled(_ enabled: Bool) {
        guard let file = loadedAudioFile else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        do {
            try next.setEnabled(enabled, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            presentError(error)
        }
    }

    func toggleLoopEnabled() {
        setLoopEnabled(!loopState.isEnabled)
    }

    func clearLoopPoints() {
        errorMessage = nil
        errorRecoverySuggestion = nil
        var next = loopState
        next.clear()
        do {
            try applyLoopState(next, fileDuration: playbackDuration)
        } catch {
            presentError(error)
        }
    }

    func jumpToLoopPointA() {
        guard let pointA = loopState.pointA else {
            return
        }
        seekFile(to: pointA)
    }

    private func applyLoopState(_ next: AudioFileLoopState, fileDuration: TimeInterval) throws {
        let range = loadedAudioFile == nil ? nil : next.activeRange(fileDuration: fileDuration)
        try coordinator.setFileLoopRange(range)
        loopState = next
        refreshInputState()
    }

    /// Refreshes `playbackCurrentTime` from the engine while a file is playing and not being scrubbed.
    func pollPlaybackPosition() {
        guard inputMode == .filePlayback, filePlaybackState.isPlaying, !isSeeking else {
            return
        }
        playbackCurrentTime = fileEngine.currentTime
    }

    var isPlaybackPositionTimerActive: Bool {
        positionTimer.isActive
    }

    private func clampedPlaybackTime(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite else {
            return 0
        }
        return min(max(time, 0), playbackDuration)
    }

    /// Refreshes `latencyMetrics` from the active engine.
    func pollLatencyMetrics() {
        let next = coordinator.currentLatencyMetrics
        if latencyMetrics != next {
            latencyMetrics = next
        }
    }

    /// Re-reads authoritative engine state after a user action or asynchronous event.
    private func refreshInputState() {
        let previousMode = inputMode
        inputMode = coordinator.mode
        engineState = engine.state
        filePlaybackState = fileEngine.state
        filePlaybackRate = fileEngine.playbackRate
        if filePlaybackState.loadedFile == nil {
            loopState.clear()
        }
        if !isSeeking {
            playbackCurrentTime = filePlaybackState.loadedFile == nil ? 0 : fileEngine.currentTime
        }
        pollLatencyMetrics()
        updatePositionTimer()
        updateLatencyTimer()
        syncEngineSideEffects()
        if inputMode != previousMode {
            persistSettings()
        }
    }

    private func updatePositionTimer() {
        if inputMode == .filePlayback && filePlaybackState.isPlaying {
            positionTimer.start(interval: Self.playbackPollingInterval) { [weak self] in
                self?.pollPlaybackPosition()
            }
        } else {
            positionTimer.stop()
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

    func dismissError() {
        errorMessage = nil
        errorRecoverySuggestion = nil
    }

    func dismissStatusNotice() {
        statusNotice = nil
    }

    /// Synchronously stops capture and observers during application termination so no tap remains muted.
    func shutdown() {
        positionTimer.stop()
        latencyTimer.stop()
        stopObservingProcesses()
        coordinator.shutdown()
        inputMonitor.shutdown()
        engineState = .stopped
        filePlaybackState = .idle
        playbackCurrentTime = 0
        latencyMetrics = nil
        isSeeking = false
        loopState.clear()
        syncEngineSideEffects()
    }

    // MARK: - Engine Event Handling

    func handleEngineEvent(_ event: AudioEngineEvent) {
        switch event {
        case .stateChanged(let newState):
            engineState = newState

        case .reconfigured(let reason, let outputDevice):
            engineState = engine.state
            permissionStatus = .granted
            errorMessage = nil
            errorRecoverySuggestion = nil
            statusNotice = Self.formatReconfiguredNotice(reason: reason, outputDevice: outputDevice)

        case .reconfigurationFailed(_, let error):
            engineState = engine.state
            statusNotice = nil
            presentError(error)

        case .targetProcessTerminated(let process):
            engineState = engine.state
            errorMessage = nil
            errorRecoverySuggestion = nil
            if case .process(let selected) = selectedSource, selected.id == process.id {
                selectedSource = .systemAudio
            }
            statusNotice = "「\(process.name)」が終了したため、キャプチャを停止しました。"
            refreshProcesses()
        }
        pollLatencyMetrics()
        updateLatencyTimer()
        syncEngineSideEffects()
    }

    func handleFileEvent(_ event: AudioFilePlaybackEvent) {
        switch event {
        case .stateChanged, .playbackFinished:
            break

        case .outputDeviceReconfigured(let outputDevice):
            errorMessage = nil
            errorRecoverySuggestion = nil
            statusNotice = Self.formatReconfiguredNotice(
                reason: .defaultOutputDeviceChanged,
                outputDevice: outputDevice
            )

        case .playbackError(let error):
            statusNotice = nil
            presentError(error)
        }
        if case .playbackFinished = event {
            isSeeking = false
        }
        refreshInputState()
    }

    // MARK: - Formatting Helpers

    static func formatPlaybackTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else {
            return "0:00"
        }
        let totalSeconds = Int(time.rounded(.down))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    static func formatPrecisePlaybackTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else {
            return "0:00.0"
        }
        let totalTenths = Int((time * 10.0).rounded())
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, minutes, seconds, tenths)
        }
        return String(format: "%d:%02d.%d", minutes, seconds, tenths)
    }

    static func formatPlaybackRate(_ rate: Float) -> String {
        String(format: "%.2fx", AudioFilePlaybackSpeed.clamped(rate))
    }

    static func formatChannelSummary(channelCount: Int) -> String {
        switch channelCount {
        case 1:
            return "モノラル → ステレオ"
        case 2:
            return "ステレオ"
        default:
            return "\(channelCount) ch → ステレオ"
        }
    }

    static func formatFileSummary(_ file: AudioFileMetadata) -> String {
        [
            file.formatLabel,
            formatSampleRate(file.sampleRate),
            formatChannelSummary(channelCount: file.channelCount),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " ・ ")
    }

    static func formatPan(_ pan: Float) -> String {
        if abs(pan) < centerSnapTolerance {
            return "C (0.00)"
        }
        if pan < 0 {
            return String(format: "L %.2f", abs(pan))
        }
        return String(format: "R %.2f", pan)
    }

    static func formatWidth(_ width: Float) -> String {
        String(format: "%.2f", width)
    }

    static func formatDepth(_ depth: Float) -> String {
        "\(Int((depth * 100.0).rounded()))%"
    }

    static func frequencyToNormalizedSlider(_ frequencyHz: Float) -> Double {
        guard frequencyHz.isFinite else {
            return 0.0
        }
        let minFreq = Double(SpatialParameters.frequencyRange.lowerBound)
        let maxFreq = Double(SpatialParameters.frequencyRange.upperBound)
        let clamped = min(max(Double(frequencyHz), minFreq), maxFreq)
        let normalized = log10(clamped / minFreq) / log10(maxFreq / minFreq)
        return min(max(normalized, 0.0), 1.0)
    }

    static func normalizedSliderToFrequency(_ normalized: Double) -> Float {
        guard normalized.isFinite else {
            return SpatialParameters.frequencyRange.lowerBound
        }
        let minFreq = Double(SpatialParameters.frequencyRange.lowerBound)
        let maxFreq = Double(SpatialParameters.frequencyRange.upperBound)
        let clamped = min(max(normalized, 0.0), 1.0)
        let freq = minFreq * pow(maxFreq / minFreq, clamped)
        return min(
            max(Float(freq), SpatialParameters.frequencyRange.lowerBound),
            SpatialParameters.frequencyRange.upperBound
        )
    }

    static func formatFrequency(_ frequencyHz: Float) -> String {
        let minFreq = SpatialParameters.frequencyRange.lowerBound
        let maxFreq = SpatialParameters.frequencyRange.upperBound
        let clamped = frequencyHz.isFinite ? min(max(frequencyHz, minFreq), maxFreq) : minFreq
        let roundedHz = clamped.rounded()
        if roundedHz < 1_000.0 {
            return "\(Int(roundedHz)) Hz"
        }
        return String(format: "%.1f kHz", Double(clamped) / 1_000.0)
    }

    static func formatSampleRate(_ sampleRate: Double) -> String {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return ""
        }
        let kHz = sampleRate / 1_000.0
        if abs(kHz.rounded() - kHz) < 0.05 {
            return "\(Int(kHz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", kHz)
    }

    static func formatLatencyMilliseconds(_ seconds: TimeInterval) -> String {
        let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0
        return String(format: "%.1f ms", clamped * 1_000.0)
    }

    static func formatCompactLatency(_ metrics: AudioLatencyMetrics) -> String {
        let roundedMs = Int((max(0, metrics.primaryLatencySeconds) * 1_000.0).rounded())
        switch metrics {
        case .liveCapture:
            return "+\(roundedMs) ms"
        case .filePlayback:
            return "出力遅延 \(roundedMs) ms"
        }
    }

    static func formatLatencyBreakdown(_ metrics: AudioLatencyMetrics) -> String {
        switch metrics {
        case .liveCapture(let live):
            let totalMs = formatLatencyMilliseconds(live.totalAddedLatencySeconds)
            let dspMs = formatLatencyMilliseconds(live.dspLatencySeconds)
            let ioMs = formatLatencyMilliseconds(live.audioIOBufferLatencySeconds)
            let outputMs = formatLatencyMilliseconds(live.outputDeviceLatencySeconds)
            let sourceKind = live.isMeasured ? "実測" : "推定"
            let ioDetail: String
            if live.ioBufferFrameSize > 0 {
                ioDetail = "（\(sourceKind) / \(live.ioBufferFrameSize) frames）"
            } else {
                ioDetail = "（\(sourceKind)）"
            }
            return [
                "Phaslit 付加レイテンシー: +\(totalMs)",
                "・DSP (STFT \(live.fftSize)): \(dspMs)",
                "・Audio I/O バッファ: \(ioMs)\(ioDetail)",
                "・出力デバイス遅延（参考）: \(outputMs)",
            ].joined(separator: "\n")

        case .filePlayback(let file):
            let totalMs = formatLatencyMilliseconds(file.totalOutputLatencySeconds)
            let dspMs = formatLatencyMilliseconds(file.dspLatencySeconds)
            let timePitchMs = formatLatencyMilliseconds(file.timePitchLatencySeconds)
            let timePitchDetail = file.isTimePitchActive ? "" : "（バイパス中）"
            let outputMs = formatLatencyMilliseconds(file.outputPresentationLatencySeconds)
            return [
                "ファイル再生 出力レイテンシー: \(totalMs)",
                "・DSP (STFT \(file.fftSize)): \(dspMs)",
                "・速度変換 (TimePitch): \(timePitchMs)\(timePitchDetail)",
                "・出力デバイス提示遅延: \(outputMs)",
            ].joined(separator: "\n")
        }
    }

    static func formatFFTPresetLabel(_ preset: DSPFFTPreset) -> String {
        switch preset {
        case .standard:
            return "標準 (2048)"
        case .lowLatency:
            return "低遅延 (1024)"
        }
    }

    static func formatFFTPresetHelp(preset: DSPFFTPreset, sampleRate: Double) -> String {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        let rateLabel = formatSampleRate(validRate)
        let standardMs = formatLatencyMilliseconds(DSPFFTPreset.standard.latencySeconds(at: validRate))
        let lowLatencyMs = formatLatencyMilliseconds(DSPFFTPreset.lowLatency.latencySeconds(at: validRate))
        let currentSummary =
            preset == .standard
            ? "現在: 標準（周波数分解能重視）"
            : "現在: 低遅延（リアルタイム応答重視）"
        return [
            "STFT FFT サイズ切替（75% オーバーラップ維持）",
            "・標準 (2048 / Hop 512): DSP 遅延 \(standardMs) @ \(rateLabel)",
            "・低遅延 (1024 / Hop 256): DSP 遅延 \(lowLatencyMs) @ \(rateLabel)",
            currentSummary,
        ].joined(separator: "\n")
    }

    static func formatReconfiguredNotice(
        reason: AudioReconfigurationReason,
        outputDevice: AudioOutputDevice
    ) -> String {
        let rateSuffix: String
        if outputDevice.sampleRate > 0 {
            rateSuffix = "（\(formatSampleRate(outputDevice.sampleRate))）"
        } else {
            rateSuffix = ""
        }

        switch reason {
        case .defaultOutputDeviceChanged:
            return "出力デバイスを「\(outputDevice.name)」\(rateSuffix)へ切り替えました。"
        case .outputDeviceDisconnected:
            return "出力デバイスの切断を検知し、「\(outputDevice.name)」\(rateSuffix)へ再接続しました。"
        case .sampleRateChanged:
            return "サンプルレート変更に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        case .streamConfigurationChanged:
            return "オーディオ構成の変化に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        case .dspConfigurationChanged:
            return "FFT サイズ変更に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        }
    }

    // MARK: - Private Helpers

    private func presentError(_ error: any Error) {
        if let captureError = error as? AudioCaptureError {
            if captureError.isLikelyPermissionError {
                permissionStatus = .denied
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
        if let activeID = selectedPresetID,
            let activePreset = presetLibrary.preset(withID: activeID),
            !activePreset.parameters.matchesAudioSettings(of: next)
        {
            selectedPresetID = nil
        }
        persistSettings()
    }

    private func persistSettings() {
        let snapshot = PersistedAppSettings(
            schemaVersion: PersistedAppSettings.currentSchemaVersion,
            parameters: parameters,
            selectedSource: persistedSelectedSource,
            visualizationMode: visualizationMode,
            selectedPresetID: selectedPresetID,
            userPresets: presetLibrary.userPresets,
            menuBarResidentEnabled: isMenuBarResidentEnabled,
            hideDockIconWhenWindowClosed: hideDockIconWhenWindowClosed,
            inputMode: inputMode,
            isFrequencyFilterExpanded: isFrequencyFilterExpanded,
            fftPreset: fftPreset,
            inputMonitor: inputMonitor.persistedSettings
        )
        settingsStore.save(snapshot)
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
