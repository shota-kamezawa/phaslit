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
        }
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

    private(set) var processes: [AudioProcess] = []
    private(set) var selectedSource: AudioCaptureSource = .systemAudio
    private(set) var engineState: AudioEngineState = .stopped
    private(set) var permissionStatus: AudioCapturePermissionStatus = .unknown
    private(set) var statusNotice: String?
    private(set) var errorMessage: String?
    private(set) var errorRecoverySuggestion: String?
    private(set) var parameters: SpatialParameters
    var visualizationMode: SpatialVisualizationMode = .map2D {
        didSet {
            syncSpectrumConsumerState()
        }
    }
    private(set) var isWindowVisible: Bool = true
    private(set) var isVisualizationAttached: Bool = false

    let parameterStore: SpatialParameterStore
    let spectrumBuffer: SpatialSpectrumBuffer
    let spectrumRenderCache: SpectrumRenderCache

    private let engine: ProcessTapAudioEngine
    private let processFetcher: ProcessListFetcher
    private let observerStarter: ProcessListObserverStarter
    private let permissionChecker: any AudioCapturePermissionChecking
    private let urlOpener: URLOpener
    private var stopObserver: (() -> Void)?

    convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        initialParameters: SpatialParameters = SpatialParameters()
    ) {
        let store = SpatialParameterStore(initial: initialParameters)
        let spectrumBuffer = SpatialSpectrumBuffer()
        let engine = ProcessTapAudioEngine(
            dspConfiguration: dspConfiguration,
            parameterStore: store,
            spectrumBuffer: spectrumBuffer
        )
        self.init(engine: engine, parameterStore: store, spectrumBuffer: spectrumBuffer)
    }

    init(
        engine: ProcessTapAudioEngine,
        parameterStore: SpatialParameterStore,
        spectrumBuffer: SpatialSpectrumBuffer = SpatialSpectrumBuffer(),
        processFetcher: @escaping ProcessListFetcher = { try AudioProcessCatalog.fetchProcesses() },
        observerStarter: @escaping ProcessListObserverStarter = PhaslitViewModel.defaultObserverStarter,
        permissionChecker: any AudioCapturePermissionChecking = CoreAudioCapturePermissionChecker(),
        urlOpener: @escaping URLOpener = { NSWorkspace.shared.open($0) }
    ) {
        self.engine = engine
        self.parameterStore = parameterStore
        self.spectrumBuffer = spectrumBuffer
        self.spectrumRenderCache = SpectrumRenderCache(configuration: spectrumBuffer.configuration)
        self.parameters = parameterStore.load()
        self.engineState = engine.state
        self.processFetcher = processFetcher
        self.observerStarter = observerStarter
        self.permissionChecker = permissionChecker
        self.urlOpener = urlOpener
        self.permissionStatus = permissionChecker.checkStatus()
        syncSpectrumConsumerState()

        engine.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleEngineEvent(event)
            }
        }
    }

    // MARK: - Derived Status

    var isRunning: Bool {
        engineState.isRunning
    }

    var isReconfiguring: Bool {
        engineState.isReconfiguring
    }

    var isActive: Bool {
        engineState.isActive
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
    }

    func setVisualizationAttached(_ attached: Bool) {
        guard isVisualizationAttached != attached else {
            return
        }
        isVisualizationAttached = attached
        syncSpectrumConsumerState()
    }

    var shouldShowPermissionGuidance: Bool {
        permissionStatus == .denied
    }

    var operationalStatus: OperationalStatus {
        switch engineState {
        case .stopped:
            return .stopped
        case .reconfiguring:
            return .reconfiguring
        case .running:
            return parameters.bypass ? .bypassed : .active
        }
    }

    var activeOutputDeviceName: String? {
        switch engineState {
        case .stopped, .reconfiguring:
            return nil
        case .running(_, let outputDevice):
            return outputDevice.name
        }
    }

    var activeOutputSampleRateText: String? {
        switch engineState {
        case .stopped, .reconfiguring:
            return nil
        case .running(_, let outputDevice):
            guard outputDevice.sampleRate > 0 else {
                return nil
            }
            return Self.formatSampleRate(outputDevice.sampleRate)
        }
    }

    var activeSourceName: String? {
        switch engineState {
        case .stopped:
            return nil
        case .running(let source, _), .reconfiguring(let source, _):
            return source.displayName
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
    }

    func refreshProcesses() {
        do {
            let fetched = try processFetcher()
            processes = fetched

            if case .process(let selected) = selectedSource {
                if let updated = fetched.first(where: { $0.id == selected.id }) {
                    selectedSource = .process(updated)
                } else if !isActive {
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
        if isActive, previous != source {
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
            _ = try engine.start(source: selectedSource)
            engineState = engine.state
            permissionStatus = .granted
        } catch {
            engineState = engine.state
            presentError(error)
        }
        syncSpectrumConsumerState()
    }

    func stop() {
        statusNotice = nil
        engine.stop()
        engineState = engine.state
        syncSpectrumConsumerState()
    }

    func toggleCapture() {
        if isActive {
            stop()
        } else {
            start()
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
        engine.setEventHandler(nil)
        stopObservingProcesses()
        engine.stop()
        engineState = .stopped
        syncSpectrumConsumerState()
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
        syncSpectrumConsumerState()
    }

    // MARK: - Formatting Helpers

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
