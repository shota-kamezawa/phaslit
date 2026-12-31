import Foundation
import Observation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLiveCapture
import PhaslitLocalization

/// Coordinates live audio process discovery, capture source selection/restoration,
/// audio capture permission checks, and live capture engine lifecycle on the main actor.
@MainActor
@Observable
final class LiveCaptureController {
    private(set) var processes: [AudioProcess] = []
    private(set) var selectedSource: AudioCaptureSource = .systemAudio
    private(set) var engineState: AudioEngineState
    private(set) var pitchTranspose: PitchTranspose
    private(set) var isPitchTransposeEnabled: Bool
    private(set) var permissionStatus: AudioCapturePermissionStatus
    private(set) var persistedSelectedSource: PersistedAudioCaptureSource

    @ObservationIgnored var onPrepareStart: (@MainActor () -> Void)?
    @ObservationIgnored var onClearFeedback: (@MainActor () -> Void)?
    @ObservationIgnored var onClearError: (@MainActor () -> Void)?
    @ObservationIgnored var onStatusNotice: (@MainActor (String?) -> Void)?
    @ObservationIgnored var onOutputDeviceFallback: (@MainActor (String?, AudioOutputDevice) -> Void)?
    @ObservationIgnored var onOutputDeviceReconfigured:
        (@MainActor (AudioReconfigurationReason, AudioOutputDevice) -> Void)?
    @ObservationIgnored var onPresentError: (@MainActor (any Error) -> Void)?
    @ObservationIgnored var onPresentRawError: (@MainActor (String, String?) -> Void)?
    @ObservationIgnored var onPersistSettings: (@MainActor () -> Void)?
    @ObservationIgnored var onStateDidChange: (@MainActor () -> Void)?
    @ObservationIgnored var onPitchTransposeDidChange: (@MainActor () -> Void)?
    @ObservationIgnored var onEngineEventProcessed: (@MainActor () -> Void)?

    @ObservationIgnored private let coordinator: AudioInputCoordinator
    @ObservationIgnored private let processFetcher: PhaslitViewModel.ProcessListFetcher
    @ObservationIgnored private let observerStarter: PhaslitViewModel.ProcessListObserverStarter
    @ObservationIgnored private let permissionChecker: any AudioCapturePermissionChecking
    @ObservationIgnored private let urlOpener: PhaslitViewModel.URLOpener
    @ObservationIgnored private var stopObserver: (() -> Void)?
    @ObservationIgnored private var hasPendingSourceRestoration: Bool

    init(
        coordinator: AudioInputCoordinator,
        persistedSelectedSource: PersistedAudioCaptureSource,
        processFetcher: @escaping PhaslitViewModel.ProcessListFetcher,
        observerStarter: @escaping PhaslitViewModel.ProcessListObserverStarter,
        permissionChecker: any AudioCapturePermissionChecking,
        urlOpener: @escaping PhaslitViewModel.URLOpener
    ) {
        self.coordinator = coordinator
        self.engineState = coordinator.liveEngine.state
        self.pitchTranspose = coordinator.liveEngine.pitchTranspose
        self.isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
        self.persistedSelectedSource = persistedSelectedSource
        self.hasPendingSourceRestoration = persistedSelectedSource != .systemAudio
        self.processFetcher = processFetcher
        self.observerStarter = observerStarter
        self.permissionChecker = permissionChecker
        self.urlOpener = urlOpener
        self.permissionStatus = permissionChecker.checkStatus()
    }

    // MARK: - Derived State

    var activeOutputDevice: AudioOutputDevice? {
        switch engineState {
        case .stopped, .reconfiguring:
            return nil
        case .running(_, let outputDevice):
            return outputDevice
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

    var isPitchTransposeDefault: Bool {
        pitchTranspose.isDefault
    }

    var formattedPitchTranspose: String {
        PhaslitFormatting.formatPitchTranspose(pitchTranspose)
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

    // MARK: - Permission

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

    func markPermissionDenied() {
        permissionStatus = .denied
    }

    @discardableResult
    func openAudioCaptureSettings() -> Bool {
        guard let url = permissionChecker.systemSettingsURL, urlOpener(url) else {
            onPresentRawError?(
                PhaslitL10n.string("error.systemSettings.openFailed"),
                PhaslitL10n.string("error.capture.recovery.openSettingsManually")
            )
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
            onPresentRawError?(
                error.localizedDescription,
                (error as? any LocalizedError)?.recoverySuggestion
            )
        }
    }

    func selectSource(_ source: AudioCaptureSource) {
        let previous = selectedSource
        selectedSource = source
        hasPendingSourceRestoration = false
        let nextPersistedSource = PersistedAudioCaptureSource(source: source)
        if persistedSelectedSource != nextPersistedSource {
            persistedSelectedSource = nextPersistedSource
            onPersistSettings?()
        }
        if engineState.isActive, previous != source {
            start()
        }
    }

    func start() {
        onClearFeedback?()
        onPrepareStart?()
        do {
            _ = try coordinator.startLiveCapture(source: selectedSource)
            engineState = coordinator.liveEngine.state
            permissionStatus = .granted
        } catch {
            engineState = coordinator.liveEngine.state
            onPresentError?(error)
        }
        onStateDidChange?()
    }

    func stop() {
        onStatusNotice?(nil)
        coordinator.stopLiveCapture()
        engineState = coordinator.liveEngine.state
        onStateDidChange?()
    }

    func toggleCapture() {
        if engineState.isActive {
            stop()
        } else {
            start()
        }
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        coordinator.setLivePitchTransposeEnabled(enabled)
        isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: transpose.semitones)
        coordinator.setLivePitchTranspose(sanitized)
        if !coordinator.liveEngine.isPitchTransposeEnabled {
            coordinator.setLivePitchTransposeEnabled(true)
        }
        pitchTranspose = coordinator.liveEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func setPitchTranspose(semitones: Int) {
        setPitchTranspose(PitchTranspose(semitones: semitones))
    }

    func resetPitchTranspose() {
        coordinator.setLivePitchTranspose(.zero)
        pitchTranspose = coordinator.liveEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func stepPitchTranspose(by delta: Int) {
        setPitchTranspose(pitchTranspose.stepped(by: delta))
    }

    func syncEngineState() {
        engineState = coordinator.liveEngine.state
        pitchTranspose = coordinator.liveEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
    }

    func handleEvent(_ event: AudioEngineEvent) {
        switch event {
        case .stateChanged(let newState):
            engineState = newState
            pitchTranspose = coordinator.liveEngine.pitchTranspose
            isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled

        case .reconfigured(let reason, let outputDevice):
            engineState = coordinator.liveEngine.state
            pitchTranspose = coordinator.liveEngine.pitchTranspose
            isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
            permissionStatus = .granted
            onClearError?()
            let isOutputDeviceSwitch: Bool
            switch reason {
            case .defaultOutputDeviceChanged, .outputDeviceSelectionChanged, .outputDeviceDisconnected:
                isOutputDeviceSwitch = true
            case .sampleRateChanged, .streamConfigurationChanged, .dspConfigurationChanged:
                isOutputDeviceSwitch = false
            }
            if isOutputDeviceSwitch, let onOutputDeviceReconfigured {
                onOutputDeviceReconfigured(reason, outputDevice)
            } else {
                onStatusNotice?(PhaslitFormatting.formatReconfiguredNotice(reason: reason, outputDevice: outputDevice))
            }

        case .reconfigurationFailed(_, let error):
            engineState = coordinator.liveEngine.state
            pitchTranspose = coordinator.liveEngine.pitchTranspose
            isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
            onStatusNotice?(nil)
            onPresentError?(error)

        case .targetProcessTerminated(let process):
            engineState = coordinator.liveEngine.state
            pitchTranspose = coordinator.liveEngine.pitchTranspose
            isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
            onClearError?()
            if case .process(let selected) = selectedSource, selected.id == process.id {
                selectedSource = .systemAudio
            }
            onStatusNotice?(PhaslitL10n.format("notice.capture.processTerminated", process.name))
            refreshProcesses()

        case .outputDeviceFallbackToSystemDefault(let unavailableDeviceUID, let fallbackDevice):
            engineState = coordinator.liveEngine.state
            pitchTranspose = coordinator.liveEngine.pitchTranspose
            isPitchTransposeEnabled = coordinator.liveEngine.isPitchTransposeEnabled
            onClearError?()
            if let onOutputDeviceFallback {
                onOutputDeviceFallback(unavailableDeviceUID, fallbackDevice)
            } else {
                onStatusNotice?(
                    PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: fallbackDevice)
                )
            }
        }
        onEngineEventProcessed?()
    }

    func shutdown() {
        stopObservingProcesses()
        engineState = .stopped
    }
}

// MARK: - PhaslitViewModel Live Capture Forwarding

extension PhaslitViewModel {
    package var processes: [AudioProcess] {
        liveCapture.processes
    }

    package var selectedSource: AudioCaptureSource {
        liveCapture.selectedSource
    }

    package var engineState: AudioEngineState {
        liveCapture.engineState
    }

    package var permissionStatus: AudioCapturePermissionStatus {
        liveCapture.permissionStatus
    }

    package var orphanedSelectedProcess: AudioProcess? {
        liveCapture.orphanedSelectedProcess
    }

    package var livePitchTranspose: PitchTranspose {
        get { liveCapture.pitchTranspose }
        set { liveCapture.setPitchTranspose(newValue) }
    }

    package var isLivePitchTransposeEnabled: Bool {
        get { liveCapture.isPitchTransposeEnabled }
        set { liveCapture.setPitchTransposeEnabled(newValue) }
    }

    package var livePitchTransposeSemitones: Int {
        get { liveCapture.pitchTranspose.semitones }
        set { liveCapture.setPitchTranspose(semitones: newValue) }
    }

    package var isLivePitchTransposeDefault: Bool {
        liveCapture.isPitchTransposeDefault
    }

    package var formattedLivePitchTranspose: String {
        liveCapture.formattedPitchTranspose
    }

    package func refreshPermissionStatus() {
        liveCapture.refreshPermissionStatus()
    }

    @discardableResult
    package func openAudioCaptureSettings() -> Bool {
        liveCapture.openAudioCaptureSettings()
    }

    package func retryAfterPermissionGrant() {
        liveCapture.retryAfterPermissionGrant()
    }

    package func startObservingProcesses() {
        liveCapture.startObservingProcesses()
        inputMonitor.startObservingDevices()
        startObservingOutputDevices()
    }

    package func stopObservingProcesses() {
        liveCapture.stopObservingProcesses()
        inputMonitor.stopObservingDevices()
        stopObservingOutputDevices()
    }

    package func refreshProcesses() {
        liveCapture.refreshProcesses()
    }

    package func selectSource(_ source: AudioCaptureSource) {
        liveCapture.selectSource(source)
    }

    package func start() {
        liveCapture.start()
    }

    package func stop() {
        liveCapture.stop()
    }

    package func toggleCapture() {
        liveCapture.toggleCapture()
    }

    package func setLivePitchTransposeEnabled(_ enabled: Bool) {
        liveCapture.setPitchTransposeEnabled(enabled)
    }

    package func setLivePitchTranspose(_ transpose: PitchTranspose) {
        liveCapture.setPitchTranspose(transpose)
    }

    package func setLivePitchTranspose(semitones: Int) {
        liveCapture.setPitchTranspose(semitones: semitones)
    }

    package func resetLivePitchTranspose() {
        liveCapture.resetPitchTranspose()
    }

    package func stepLivePitchTranspose(by delta: Int) {
        liveCapture.stepPitchTranspose(by: delta)
    }

    package func handleEngineEvent(_ event: AudioEngineEvent) {
        liveCapture.handleEvent(event)
    }
}
