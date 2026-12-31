import AppKit
import Foundation
import Observation
import PhaslitCoreAudioHAL
import PhaslitInputMonitor
import PhaslitLocalization

/// State and control coordinator for independent low-latency hardware input monitoring.
///
/// Manages input device enumeration and live plug/unplug observation, microphone authorization
/// requests and System Settings guidance, lock-free real-time gain/routing/mute updates,
/// buffer size presets, window-visibility-gated level/latency polling, and acoustic feedback
/// risk detection. Always starts stopped (`OFF`) on launch to prevent unintended feedback.
@MainActor
@Observable
package final class InputMonitorViewModel {
    package typealias URLOpener = @MainActor (URL) -> Bool
    package typealias OutputDeviceProvider = @Sendable () -> AudioOutputDevice?

    package static let levelPollingInterval: TimeInterval = 0.05
    package static let latencyPollingInterval: TimeInterval = 0.25

    package private(set) var inputDevices: [AudioInputDevice] = []
    package private(set) var selectedInputDeviceUID: String?
    package private(set) var engineState: InputMonitorEngineState = .stopped
    package private(set) var parameters: InputMonitorParameters
    package private(set) var bufferSize: InputMonitorBufferSize
    package var isExpanded: Bool {
        didSet {
            if !isInitializing && isExpanded != oldValue {
                notifySettingsChanged()
            }
        }
    }
    package private(set) var microphonePermissionStatus: MicrophonePermissionStatus
    package private(set) var isRequestingPermission: Bool = false
    package private(set) var levelSnapshot: InputMonitorLevelSnapshot = .silent
    package private(set) var latencyMetrics: InputMonitorLatencyMetrics?
    package private(set) var currentOutputDevice: AudioOutputDevice?
    package private(set) var outputDeviceSelection: AudioOutputDeviceSelection
    package private(set) var statusNotice: String?
    package private(set) var errorMessage: String?
    package private(set) var errorRecoverySuggestion: String?
    package private(set) var isWindowVisible: Bool = true

    package let latencyUIState = LatencyBadgeUIState()

    @ObservationIgnored package var onSettingsChanged: (@MainActor (PersistedInputMonitorSettings) -> Void)?
    @ObservationIgnored package var onActiveStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored package var onOutputDeviceFallback: (@MainActor (String?, AudioOutputDevice) -> Void)?
    @ObservationIgnored package var shouldSuppressOutputReconfiguredNotice:
        (@MainActor (InputMonitorReconfigurationReason, AudioOutputDevice) -> Bool)?
    @ObservationIgnored package var resolvedOutputDeviceProvider: (@MainActor () -> AudioOutputDevice?)?

    private let engine: InputMonitorAudioEngine
    private let deviceObserverFactory: any AudioInputDeviceObserverFactory
    private let outputDeviceProvider: OutputDeviceProvider
    private let urlOpener: URLOpener
    @ObservationIgnored private let levelTimer = PlaybackPositionTimer()
    @ObservationIgnored private let latencyTimer = PlaybackPositionTimer()
    private var deviceObserver: (any AudioInputDeviceObserving)?
    private var permissionRequestGeneration: UInt64 = 0
    private var isInitializing: Bool = true

    package init(
        engine: InputMonitorAudioEngine = InputMonitorAudioEngine(),
        deviceObserverFactory: any AudioInputDeviceObserverFactory = CoreAudioInputDeviceObserverFactory(),
        outputDeviceProvider: @escaping OutputDeviceProvider = { try? CoreAudioHAL.defaultOutputDevice() },
        urlOpener: @escaping URLOpener = { NSWorkspace.shared.open($0) },
        initialSettings: PersistedInputMonitorSettings = PersistedInputMonitorSettings()
    ) {
        let initialParameters = InputMonitorParameters(
            gain: initialSettings.gain,
            channelRouting: initialSettings.channelRouting,
            isMuted: false
        )
        engine.updateParameters(initialParameters)
        if engine.bufferSize != initialSettings.bufferSize, !engine.state.isActive {
            try? engine.setBufferSize(initialSettings.bufferSize)
        }

        self.engine = engine
        self.deviceObserverFactory = deviceObserverFactory
        self.outputDeviceProvider = outputDeviceProvider
        self.urlOpener = urlOpener
        self.selectedInputDeviceUID = initialSettings.selectedInputDeviceUID
        self.engineState = engine.state
        self.parameters = engine.parameters
        self.bufferSize = engine.bufferSize
        self.isExpanded = initialSettings.isExpanded
        self.microphonePermissionStatus = engine.microphonePermissionStatus()
        self.outputDeviceSelection = engine.outputDeviceSelection
        self.currentOutputDevice = engine.state.activeOutputDevice ?? outputDeviceProvider()
        self.latencyMetrics = engine.latencyMetrics
        self.isInitializing = false

        engine.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleEngineEvent(event)
            }
        }
    }

    // MARK: - Derived State

    package var isRunning: Bool {
        engineState.isRunning
    }

    package var isReconfiguring: Bool {
        engineState.isReconfiguring
    }

    package var isActive: Bool {
        engineState.isActive
    }

    /// Reflected ON/OFF state for UI toggle controls (includes active sessions and in-flight permission prompt).
    package var isMonitoringToggleOn: Bool {
        isActive || isRequestingPermission
    }

    /// Currently selected hardware input device, falling back to the system default or first available device.
    package var selectedInputDevice: AudioInputDevice? {
        if let uid = selectedInputDeviceUID,
            let matched = inputDevices.first(where: { $0.uid == uid })
        {
            return matched
        }
        if let active = engineState.activeInputDevice {
            return active
        }
        return inputDevices.first(where: \.isDefault) ?? inputDevices.first
    }

    /// Effective output device receiving monitored audio (or the resolved target output while stopped).
    package var effectiveOutputDevice: AudioOutputDevice? {
        engineState.activeOutputDevice ?? currentOutputDevice
    }

    package var effectiveOutputDeviceLabel: String? {
        effectiveOutputDevice.map(PhaslitFormatting.formatEffectiveOutputDeviceLabel)
    }

    /// Selectable channel routings matching the selected input device's hardware channel count.
    package var availableChannelRoutings: [InputMonitorChannelRouting] {
        let channelCount = max(1, selectedInputDevice?.inputChannelCount ?? 1)
        return InputMonitorChannelRouting.availableOptions(forInputChannelCount: channelCount)
    }

    package var gain: Float {
        get { parameters.gain }
        set { setGain(newValue) }
    }

    package var isMuted: Bool {
        get { parameters.isMuted }
        set { setMuted(newValue) }
    }

    package var channelRouting: InputMonitorChannelRouting {
        get { parameters.channelRouting }
        set { selectChannelRouting(newValue) }
    }

    package var selectedBufferSize: InputMonitorBufferSize {
        get { bufferSize }
        set { selectBufferSize(newValue) }
    }

    package var formattedGain: String {
        Self.formatGain(parameters.gain)
    }

    /// Whether the inline microphone permission guidance banner should be shown.
    package var shouldShowPermissionGuidance: Bool {
        microphonePermissionStatus.needsSystemSettingsGuidance
    }

    /// Returns `true` when both the selected input and active/default output are built-in Mac devices,
    /// indicating elevated acoustic feedback (howling) risk.
    package var hasFeedbackRisk: Bool {
        guard let input = selectedInputDevice, let output = effectiveOutputDevice else {
            return false
        }
        return input.transportType.isBuiltIn && output.transportType.isBuiltIn
    }

    /// Latest latency metrics, falling back to a direct read while running with the window hidden.
    package var effectiveLatencyMetrics: InputMonitorLatencyMetrics? {
        guard isRunning else {
            return nil
        }
        return latencyMetrics ?? engine.latencyMetrics
    }

    package var compactLatencyText: String? {
        effectiveLatencyMetrics.map { Self.formatCompactLatency($0) }
    }

    package var latencyBreakdownText: String? {
        effectiveLatencyMetrics.map { Self.formatLatencyBreakdown($0) }
    }

    /// Menu bar toggle label summarizing input monitoring state and round-trip latency.
    package var menuBarToggleLabel: String {
        if isReconfiguring {
            return PhaslitL10n.string("inputMonitor.menuBar.reconfiguring")
        }
        if isRunning {
            if let latency = compactLatencyText {
                return PhaslitL10n.format("inputMonitor.menuBar.onWithLatency", latency)
            }
            return PhaslitL10n.string("inputMonitor.menuBar.on")
        }
        return PhaslitL10n.string("inputMonitor.title")
    }

    /// Secondary status line for the menu bar when input monitoring is active or requires permission.
    package var menuBarStatusDetail: String? {
        if shouldShowPermissionGuidance {
            return PhaslitL10n.string("inputMonitor.menuBar.micPermissionRequired")
        }
        if isReconfiguring, let input = engineState.activeInputDevice {
            return PhaslitL10n.format("inputMonitor.menuBar.detail.reconfiguring", input.name)
        }
        if isRunning, let input = engineState.activeInputDevice {
            if let latency = compactLatencyText {
                return PhaslitL10n.format("inputMonitor.menuBar.detail.activeWithLatency", input.name, latency)
            }
            return PhaslitL10n.format("inputMonitor.menuBar.detail.active", input.name)
        }
        return nil
    }

    package var isLevelPollingTimerActive: Bool {
        levelTimer.isActive
    }

    package var isLatencyPollingTimerActive: Bool {
        latencyTimer.isActive
    }

    package var persistedSettings: PersistedInputMonitorSettings {
        PersistedInputMonitorSettings(
            selectedInputDeviceUID: selectedInputDeviceUID,
            channelRouting: parameters.channelRouting,
            gain: parameters.gain,
            bufferSize: bufferSize,
            isExpanded: isExpanded
        )
    }

    // MARK: - Window Visibility & App Lifecycle

    package func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else {
            return
        }
        isWindowVisible = visible
        if visible && isRunning {
            pollLevelSnapshot()
            pollLatencyMetrics()
        }
        updatePollingTimers()
    }

    package func handleApplicationDidBecomeActive() {
        refreshPermissionStatus()
        refreshInputDevices()
        if isRunning && isWindowVisible {
            pollLevelSnapshot()
            pollLatencyMetrics()
        }
    }

    package func shutdown() {
        permissionRequestGeneration &+= 1
        isRequestingPermission = false
        levelTimer.stop()
        latencyTimer.stop()
        stopObservingDevices()
        engine.stop()
        engineState = .stopped
        levelSnapshot = .silent
        latencyMetrics = nil
        onActiveStateChanged?()
    }

    // MARK: - Device Discovery & Observation

    package func startObservingDevices() {
        refreshPermissionStatus()
        refreshInputDevices()
        guard deviceObserver == nil else {
            return
        }
        let observer = deviceObserverFactory.makeObserver { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshInputDevices()
            }
        }
        observer.start()
        deviceObserver = observer
    }

    package func stopObservingDevices() {
        deviceObserver?.stop()
        deviceObserver = nil
    }

    /// Applies the shared output device selection to the input monitor engine and updates the resolved output device.
    package func setOutputDeviceSelection(
        _ selection: AudioOutputDeviceSelection,
        resolvedOutputDevice: AudioOutputDevice? = nil
    ) {
        outputDeviceSelection = selection
        engine.setOutputDeviceSelection(selection)
        if engineState.activeOutputDevice == nil {
            currentOutputDevice = resolvedOutputDevice ?? resolveFallbackOutputDevice()
        }
    }

    /// Updates the resolved output device used for display labels and feedback-risk evaluation while stopped.
    package func updateResolvedOutputDevice(_ outputDevice: AudioOutputDevice?) {
        if engineState.activeOutputDevice == nil {
            currentOutputDevice = outputDevice ?? outputDeviceProvider()
        }
    }

    package func refreshInputDevices() {
        currentOutputDevice = engineState.activeOutputDevice ?? resolveFallbackOutputDevice()
        do {
            let fetched = try engine.availableInputDevices()
            inputDevices = fetched

            if let currentUID = selectedInputDeviceUID {
                if let matched = fetched.first(where: { $0.uid == currentUID }) {
                    reconcileChannelRouting(for: matched)
                } else if !engineState.isActive {
                    let fallback = fetched.first(where: \.isDefault) ?? fetched.first
                    let fallbackUID = fallback?.uid
                    if selectedInputDeviceUID != fallbackUID {
                        selectedInputDeviceUID = fallbackUID
                        notifySettingsChanged()
                    }
                    if let fallback {
                        reconcileChannelRouting(for: fallback)
                    }
                }
            } else if let fallback = fetched.first(where: \.isDefault) ?? fetched.first {
                reconcileChannelRouting(for: fallback)
            }
        } catch {
            presentError(error)
        }
    }

    package func selectInputDevice(uid: String) {
        guard let target = inputDevices.first(where: { $0.uid == uid }) else {
            return
        }
        let previousUID = selectedInputDeviceUID
        selectedInputDeviceUID = target.uid
        reconcileChannelRouting(for: target)
        if previousUID != target.uid {
            notifySettingsChanged()
        }

        if engineState.isActive {
            errorMessage = nil
            errorRecoverySuggestion = nil
            statusNotice = nil
            do {
                let outputDevice = try engine.switchInputDevice(to: target)
                engineState = engine.state
                currentOutputDevice = outputDevice
                pollLevelSnapshot()
                pollLatencyMetrics()
            } catch {
                engineState = engine.state
                presentError(error)
            }
            updatePollingTimers()
            onActiveStateChanged?()
        }
    }

    // MARK: - Real-Time Parameters & Buffer Size

    package func setGain(_ gain: Float) {
        let sanitized = InputMonitorParameters.sanitizeGain(gain)
        guard abs(sanitized - parameters.gain) >= 1e-5 else {
            return
        }
        parameters = engine.setGain(sanitized)
        notifySettingsChanged()
    }

    package func setMuted(_ isMuted: Bool) {
        guard isMuted != parameters.isMuted else {
            return
        }
        parameters = engine.setMuted(isMuted)
    }

    package func toggleMuted() {
        setMuted(!parameters.isMuted)
    }

    package func selectChannelRouting(_ routing: InputMonitorChannelRouting) {
        let resolved: InputMonitorChannelRouting
        if let device = selectedInputDevice {
            resolved = routing.resolved(forInputChannelCount: device.inputChannelCount)
        } else {
            resolved = routing
        }
        guard resolved != parameters.channelRouting else {
            return
        }
        parameters = engine.setChannelRouting(resolved)
        notifySettingsChanged()
    }

    package func selectBufferSize(_ newBufferSize: InputMonitorBufferSize) {
        guard newBufferSize != bufferSize else {
            return
        }
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil
        do {
            try engine.setBufferSize(newBufferSize)
            bufferSize = engine.bufferSize
            engineState = engine.state
            currentOutputDevice = engineState.activeOutputDevice ?? resolveFallbackOutputDevice()
            notifySettingsChanged()
            if isRunning {
                pollLatencyMetrics()
            }
        } catch {
            bufferSize = engine.bufferSize
            engineState = engine.state
            levelSnapshot = .silent
            latencyMetrics = nil
            presentError(error)
        }
        updatePollingTimers()
        onActiveStateChanged?()
    }

    // MARK: - Monitoring Lifecycle & Microphone Permission

    package func refreshPermissionStatus() {
        microphonePermissionStatus = engine.microphonePermissionStatus()
    }

    package func setMonitoringEnabled(_ enabled: Bool) {
        if enabled {
            if isActive || isRequestingPermission {
                return
            }
            Task { @MainActor [weak self] in
                await self?.startMonitoringAsync()
            }
        } else {
            stop()
        }
    }

    package func toggleMonitoring() {
        setMonitoringEnabled(!isMonitoringToggleOn)
    }

    /// Requests microphone authorization if undetermined, then starts hardware input monitoring.
    package func startMonitoringAsync() async {
        errorMessage = nil
        errorRecoverySuggestion = nil
        statusNotice = nil

        let currentStatus = engine.microphonePermissionStatus()
        microphonePermissionStatus = currentStatus

        switch currentStatus {
        case .authorized:
            startAuthorizedMonitoring()

        case .denied, .restricted:
            isExpanded = true

        case .notDetermined:
            guard !isRequestingPermission else {
                return
            }
            permissionRequestGeneration &+= 1
            let generation = permissionRequestGeneration
            isRequestingPermission = true

            let updatedStatus = await engine.requestMicrophonePermission()
            guard permissionRequestGeneration == generation else {
                return
            }
            isRequestingPermission = false
            microphonePermissionStatus = updatedStatus

            if updatedStatus.isAuthorized {
                startAuthorizedMonitoring()
            } else if updatedStatus.needsSystemSettingsGuidance {
                isExpanded = true
            }
        }
    }

    package func stop() {
        permissionRequestGeneration &+= 1
        isRequestingPermission = false
        statusNotice = nil
        engine.stop()
        engineState = engine.state
        levelSnapshot = .silent
        latencyMetrics = nil
        currentOutputDevice = resolveFallbackOutputDevice()
        updatePollingTimers()
        onActiveStateChanged?()
    }

    @discardableResult
    package func openMicrophoneSettings() -> Bool {
        guard let url = engine.microphoneSettingsURL, urlOpener(url) else {
            errorMessage = PhaslitL10n.string("error.systemSettings.openFailed")
            errorRecoverySuggestion = PhaslitL10n.string("error.inputMonitor.recovery.openSettingsManually")
            return false
        }
        return true
    }

    package func retryAfterPermissionGrant() {
        refreshPermissionStatus()
        Task { @MainActor [weak self] in
            await self?.startMonitoringAsync()
        }
    }

    package func dismissError() {
        errorMessage = nil
        errorRecoverySuggestion = nil
    }

    package func dismissStatusNotice() {
        statusNotice = nil
    }

    // MARK: - Telemetry Polling

    package func pollLevelSnapshot() {
        guard isRunning else {
            if levelSnapshot != .silent {
                levelSnapshot = .silent
            }
            return
        }
        let next = engine.levelSnapshot
        if levelSnapshot != next {
            levelSnapshot = next
        }
    }

    package func pollLatencyMetrics() {
        guard isRunning else {
            if latencyMetrics != nil {
                latencyMetrics = nil
            }
            return
        }
        let next = engine.latencyMetrics
        if latencyMetrics != next {
            latencyMetrics = next
        }
    }

    // MARK: - Engine Event Handling

    package func handleEngineEvent(_ event: InputMonitorEngineEvent) {
        switch event {
        case .stateChanged(let newState):
            engineState = newState
            currentOutputDevice = newState.activeOutputDevice ?? resolveFallbackOutputDevice()
            if !newState.isRunning {
                levelSnapshot = .silent
                latencyMetrics = nil
            }

        case .inputDeviceDisconnected(let disconnectedDevice):
            engineState = engine.state
            levelSnapshot = .silent
            latencyMetrics = nil
            errorMessage = nil
            errorRecoverySuggestion = nil
            statusNotice = PhaslitL10n.format("notice.inputMonitor.deviceDisconnected", disconnectedDevice.name)
            refreshInputDevices()

        case .reconfigured(let reason, let inputDevice, let outputDevice, _):
            engineState = engine.state
            currentOutputDevice = outputDevice
            microphonePermissionStatus = .authorized
            errorMessage = nil
            errorRecoverySuggestion = nil
            if shouldSuppressOutputReconfiguredNotice?(reason, outputDevice) == true {
                statusNotice = nil
            } else {
                statusNotice = Self.formatReconfiguredNotice(
                    reason: reason,
                    inputDevice: inputDevice,
                    outputDevice: outputDevice
                )
            }
            if isWindowVisible {
                pollLevelSnapshot()
                pollLatencyMetrics()
            }

        case .reconfigurationFailed(_, let error):
            engineState = engine.state
            levelSnapshot = .silent
            latencyMetrics = nil
            statusNotice = nil
            presentError(error)

        case .outputDeviceFallbackToSystemDefault(let unavailableDeviceUID, let fallbackDevice):
            engineState = engine.state
            outputDeviceSelection = engine.outputDeviceSelection
            currentOutputDevice = fallbackDevice
            errorMessage = nil
            errorRecoverySuggestion = nil
            if let onOutputDeviceFallback {
                statusNotice = nil
                onOutputDeviceFallback(unavailableDeviceUID, fallbackDevice)
            } else {
                statusNotice = PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: fallbackDevice)
            }
            if isWindowVisible {
                pollLevelSnapshot()
                pollLatencyMetrics()
            }
        }

        updatePollingTimers()
        onActiveStateChanged?()
    }

    // MARK: - Formatting Helpers

    package static func formatGain(_ gain: Float) -> String {
        let sanitized = InputMonitorParameters.sanitizeGain(gain)
        return "\(Int((sanitized * 100.0).rounded()))%"
    }

    nonisolated package static func formatCompactLatency(_ metrics: InputMonitorLatencyMetrics) -> String {
        let ms = max(0, metrics.totalRoundTripLatencyMilliseconds)
        return String(format: "%.1f ms", ms)
    }

    nonisolated package static func formatLatencyMilliseconds(_ seconds: TimeInterval) -> String {
        let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0
        return String(format: "%.1f ms", clamped * 1_000.0)
    }

    nonisolated package static func formatLatencyBreakdown(_ metrics: InputMonitorLatencyMetrics) -> String {
        let totalMs = formatLatencyMilliseconds(metrics.totalRoundTripLatencySeconds)
        let inputMs = formatLatencyMilliseconds(metrics.inputDeviceLatencySeconds)
        let ioMs = formatLatencyMilliseconds(metrics.audioIOBufferLatencySeconds)
        let outputMs = formatLatencyMilliseconds(metrics.outputDeviceLatencySeconds)
        let sourceKind = PhaslitL10n.string(metrics.isMeasured ? "latency.source.measured" : "latency.source.estimated")
        let ioLine =
            metrics.ioBufferFrameSize > 0
            ? PhaslitL10n.format(
                "latency.breakdown.ioBufferWithFrames", ioMs, sourceKind, Int(metrics.ioBufferFrameSize))
            : PhaslitL10n.format("latency.breakdown.ioBuffer", ioMs, sourceKind)
        let topologyLabel = PhaslitL10n.string(
            metrics.isAggregateDevice ? "latency.topology.privateAggregate" : "latency.topology.singleDevice"
        )
        var lines = [
            PhaslitL10n.format("latency.breakdown.inputMonitor.header", totalMs),
            PhaslitL10n.format("latency.breakdown.inputMonitor.inputAD", inputMs),
            ioLine,
            PhaslitL10n.format("latency.breakdown.inputMonitor.outputDA", outputMs),
        ]
        if metrics.sampleRate > 0 {
            let rateLabel = PhaslitFormatting.formatSampleRate(metrics.sampleRate)
            lines.append(
                PhaslitL10n.format("latency.breakdown.inputMonitor.topologyWithRate", topologyLabel, rateLabel))
        } else {
            lines.append(PhaslitL10n.format("latency.breakdown.inputMonitor.topology", topologyLabel))
        }
        return lines.joined(separator: "\n")
    }

    package static func formatDeviceLabel(_ device: AudioInputDevice) -> String {
        let chLabel = "\(device.inputChannelCount) ch"
        if device.isDefault {
            return PhaslitL10n.format("inputMonitor.device.defaultWithChannels", device.name, chLabel)
        }
        return PhaslitL10n.format("inputMonitor.device.withChannels", device.name, chLabel)
    }

    package static func formatBufferSizeChipLabel(_ bufferSize: InputMonitorBufferSize) -> String {
        "\(bufferSize.rawValue)"
    }

    package static func formatReconfiguredNotice(
        reason: InputMonitorReconfigurationReason,
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice
    ) -> String {
        let outputLabel = PhaslitFormatting.formatEffectiveOutputDeviceLabel(outputDevice)
        switch reason {
        case .defaultOutputDeviceChanged, .outputDeviceSelectionChanged:
            return PhaslitL10n.format("notice.inputMonitor.outputDeviceChanged", outputLabel)
        case .outputDeviceDisconnected:
            return PhaslitL10n.format("notice.inputMonitor.outputDeviceDisconnected", outputLabel)
        case .inputSampleRateChanged, .outputSampleRateChanged:
            return PhaslitL10n.format("notice.inputMonitor.sampleRateChanged", inputDevice.name, outputLabel)
        case .inputStreamConfigurationChanged, .outputStreamConfigurationChanged:
            return PhaslitL10n.string("notice.inputMonitor.streamConfigChanged")
        }
    }

    // MARK: - Private Helpers

    private func startAuthorizedMonitoring() {
        if inputDevices.isEmpty {
            refreshInputDevices()
        }

        let targetDevice = selectedInputDevice
        if let targetDevice {
            reconcileChannelRouting(for: targetDevice)
        }

        engine.updateParameters(parameters)

        do {
            let outputDevice = try engine.start(inputDevice: targetDevice, bufferSize: bufferSize)
            engineState = engine.state
            currentOutputDevice = outputDevice
            microphonePermissionStatus = .authorized
            if selectedInputDeviceUID == nil, let activeInput = engineState.activeInputDevice {
                selectedInputDeviceUID = activeInput.uid
                notifySettingsChanged()
            }
            if isWindowVisible {
                pollLevelSnapshot()
                pollLatencyMetrics()
            }
        } catch {
            engineState = engine.state
            levelSnapshot = .silent
            latencyMetrics = nil
            presentError(error)
        }
        updatePollingTimers()
        onActiveStateChanged?()
    }

    private func reconcileChannelRouting(for device: AudioInputDevice) {
        let resolved = parameters.channelRouting.resolved(forInputChannelCount: device.inputChannelCount)
        guard resolved != parameters.channelRouting else {
            return
        }
        parameters = engine.setChannelRouting(resolved)
        notifySettingsChanged()
    }

    private func updatePollingTimers() {
        if isRunning && isWindowVisible {
            levelTimer.start(interval: Self.levelPollingInterval) { [weak self] in
                self?.pollLevelSnapshot()
            }
            latencyTimer.start(interval: Self.latencyPollingInterval) { [weak self] in
                self?.pollLatencyMetrics()
            }
        } else {
            levelTimer.stop()
            latencyTimer.stop()
        }
    }

    private func presentError(_ error: any Error) {
        if let monitorError = error as? InputMonitorError {
            if case .microphonePermissionDenied(let status) = monitorError {
                microphonePermissionStatus = status
                if status.needsSystemSettingsGuidance {
                    isExpanded = true
                }
            }
            errorMessage = monitorError.localizedDescription
            errorRecoverySuggestion = monitorError.recoverySuggestion
        } else {
            errorMessage = error.localizedDescription
            errorRecoverySuggestion = (error as? any LocalizedError)?.recoverySuggestion
        }
    }

    private func resolveFallbackOutputDevice() -> AudioOutputDevice? {
        if let resolved = resolvedOutputDeviceProvider?() {
            return resolved
        }
        return outputDeviceProvider()
    }

    private func notifySettingsChanged() {
        onSettingsChanged?(persistedSettings)
    }
}
