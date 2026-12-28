import Foundation
import Observation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback

/// Coordinates local audio file transport, scrubbing, variable playback speed, A-B loop state,
/// and playback position polling on the main actor.
@MainActor
@Observable
final class FilePlaybackController {
    private(set) var state: AudioFilePlaybackState
    private(set) var currentTime: TimeInterval = 0
    private(set) var isSeeking: Bool = false
    private(set) var playbackRate: Float
    private(set) var pitchTranspose: PitchTranspose
    private(set) var isPitchTransposeEnabled: Bool
    private(set) var loopState = AudioFileLoopState()

    @ObservationIgnored var onPreparePlayback: (@MainActor () -> Void)?
    @ObservationIgnored var onClearFeedback: (@MainActor () -> Void)?
    @ObservationIgnored var onClearError: (@MainActor () -> Void)?
    @ObservationIgnored var onStatusNotice: (@MainActor (String?) -> Void)?
    @ObservationIgnored var onOutputDeviceFallback: (@MainActor (String?, AudioOutputDevice) -> Void)?
    @ObservationIgnored var onOutputDeviceReconfigured: (@MainActor (AudioOutputDevice) -> Void)?
    @ObservationIgnored var onPresentError: (@MainActor (any Error) -> Void)?
    @ObservationIgnored var onStateDidChange: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackRateDidChange: (@MainActor () -> Void)?
    @ObservationIgnored var onPitchTransposeDidChange: (@MainActor () -> Void)?

    @ObservationIgnored private let coordinator: AudioInputCoordinator
    @ObservationIgnored private let pollingInterval: TimeInterval
    @ObservationIgnored private let positionTimer = PlaybackPositionTimer()

    init(
        coordinator: AudioInputCoordinator,
        pollingInterval: TimeInterval = PhaslitViewModel.playbackPollingInterval
    ) {
        self.coordinator = coordinator
        self.pollingInterval = pollingInterval
        self.state = coordinator.fileEngine.state
        self.playbackRate = coordinator.fileEngine.playbackRate
        self.pitchTranspose = coordinator.fileEngine.pitchTranspose
        self.isPitchTransposeEnabled = coordinator.fileEngine.isPitchTransposeEnabled
    }

    // MARK: - Derived State

    var loadedAudioFile: AudioFileMetadata? {
        state.loadedFile
    }

    var playbackDuration: TimeInterval {
        loadedAudioFile?.duration ?? 0
    }

    var isPlaybackRateDefault: Bool {
        AudioFilePlaybackSpeed.isDefault(playbackRate)
    }

    var formattedPlaybackRate: String {
        PhaslitFormatting.formatPlaybackRate(playbackRate)
    }

    var isPitchTransposeDefault: Bool {
        pitchTranspose.isDefault
    }

    var formattedPitchTranspose: String {
        PhaslitFormatting.formatPitchTranspose(pitchTranspose)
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

    var activeOutputDevice: AudioOutputDevice? {
        if case .playing(_, let outputDevice) = state {
            return outputDevice
        }
        return nil
    }

    var activeSourceName: String? {
        state.isPlaying ? loadedAudioFile?.fileName : nil
    }

    var isPositionTimerActive: Bool {
        positionTimer.isActive
    }

    // MARK: - Transport & Seeking

    func loadAudioFile(at url: URL) {
        onClearFeedback?()
        do {
            try coordinator.loadAudioFile(at: url)
            isSeeking = false
            loopState.clear()
        } catch {
            onPresentError?(error)
        }
        notifyStateChanged()
    }

    func playFile() {
        onClearFeedback?()
        onPreparePlayback?()
        do {
            try coordinator.playFile()
        } catch {
            onPresentError?(error)
        }
        notifyStateChanged()
    }

    func pauseFile() {
        coordinator.pauseFile()
        notifyStateChanged()
    }

    func stopFile() {
        coordinator.stopFile()
        isSeeking = false
        notifyStateChanged()
    }

    func toggleFilePlayback() {
        if state.isPlaying {
            pauseFile()
        } else {
            playFile()
        }
    }

    /// Seeks to loop point A when A-B loop is active with point A configured, otherwise to 0:00,
    /// preserving the current playing or paused/stopped state.
    func returnToStart() {
        guard loadedAudioFile != nil else {
            return
        }
        let targetTime: TimeInterval
        if loopState.isEnabled, let pointA = loopState.pointA {
            targetTime = pointA
        } else {
            targetTime = 0
        }
        seekFile(to: targetTime)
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
        currentTime = clampedPlaybackTime(time)
    }

    func endSeeking(at time: TimeInterval) {
        isSeeking = false
        seekFile(to: time)
    }

    /// Seeks relative to the live engine playback position, clamping to the loaded file's duration.
    func seekFile(by delta: TimeInterval) {
        guard loadedAudioFile != nil, !isSeeking, delta.isFinite else {
            return
        }
        seekFile(to: coordinator.fileEngine.currentTime + delta)
    }

    func seekFile(to time: TimeInterval) {
        guard loadedAudioFile != nil else {
            return
        }
        do {
            try coordinator.seekFile(to: clampedPlaybackTime(time))
        } catch {
            onPresentError?(error)
        }
        notifyStateChanged()
    }

    // MARK: - Playback Speed & A-B Loop

    func setPlaybackRate(_ rate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(rate)
        coordinator.setFilePlaybackRate(clamped)
        playbackRate = coordinator.fileEngine.playbackRate
        onPlaybackRateDidChange?()
    }

    func resetPlaybackRate() {
        setPlaybackRate(AudioFilePlaybackSpeed.defaultRate)
    }

    func stepPlaybackRate(by delta: Float) {
        setPlaybackRate(AudioFilePlaybackSpeed.stepped(playbackRate, by: delta))
    }

    func setPitchTransposeEnabled(_ enabled: Bool) {
        coordinator.setFilePitchTransposeEnabled(enabled)
        isPitchTransposeEnabled = coordinator.fileEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: transpose.semitones)
        coordinator.setFilePitchTranspose(sanitized)
        if !coordinator.fileEngine.isPitchTransposeEnabled {
            coordinator.setFilePitchTransposeEnabled(true)
        }
        pitchTranspose = coordinator.fileEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.fileEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func setPitchTranspose(semitones: Int) {
        setPitchTranspose(PitchTranspose(semitones: semitones))
    }

    func resetPitchTranspose() {
        coordinator.setFilePitchTranspose(.zero)
        pitchTranspose = coordinator.fileEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.fileEngine.isPitchTransposeEnabled
        onPitchTransposeDidChange?()
    }

    func stepPitchTranspose(by delta: Int) {
        setPitchTranspose(pitchTranspose.stepped(by: delta))
    }

    func setLoopPointA(at time: TimeInterval? = nil) {
        guard let file = loadedAudioFile else {
            return
        }
        onClearError?()
        var next = loopState
        do {
            try next.setPointA(time ?? currentTime, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            onPresentError?(error)
        }
    }

    func setLoopPointB(at time: TimeInterval? = nil) {
        guard let file = loadedAudioFile else {
            return
        }
        onClearError?()
        var next = loopState
        do {
            try next.setPointB(time ?? currentTime, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            onPresentError?(error)
        }
    }

    func nudgeLoopPointA(by delta: TimeInterval) {
        guard let file = loadedAudioFile, loopState.pointA != nil else {
            return
        }
        onClearError?()
        var next = loopState
        do {
            try next.nudgePointA(by: delta, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            onPresentError?(error)
        }
    }

    func nudgeLoopPointB(by delta: TimeInterval) {
        guard let file = loadedAudioFile, loopState.pointB != nil else {
            return
        }
        onClearError?()
        var next = loopState
        do {
            try next.nudgePointB(by: delta, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            onPresentError?(error)
        }
    }

    func setLoopEnabled(_ enabled: Bool) {
        guard let file = loadedAudioFile else {
            return
        }
        onClearError?()
        var next = loopState
        do {
            try next.setEnabled(enabled, fileDuration: file.duration)
            try applyLoopState(next, fileDuration: file.duration)
        } catch {
            onPresentError?(error)
        }
    }

    func toggleLoopEnabled() {
        setLoopEnabled(!loopState.isEnabled)
    }

    func clearLoopPoints() {
        onClearError?()
        var next = loopState
        next.clear()
        do {
            try applyLoopState(next, fileDuration: playbackDuration)
        } catch {
            onPresentError?(error)
        }
    }

    func jumpToLoopPointA() {
        guard let pointA = loopState.pointA else {
            return
        }
        seekFile(to: pointA)
    }

    // MARK: - Polling, Synchronization & Events

    /// Refreshes `currentTime` from the engine while a file is playing and not being scrubbed.
    func pollPlaybackPosition(isFileMode: Bool) {
        guard isFileMode, state.isPlaying, !isSeeking else {
            return
        }
        currentTime = coordinator.fileEngine.currentTime
    }

    /// Synchronizes local playback state and position timer with the underlying file engine.
    func syncWithEngine(isFileMode: Bool) {
        state = coordinator.fileEngine.state
        playbackRate = coordinator.fileEngine.playbackRate
        pitchTranspose = coordinator.fileEngine.pitchTranspose
        isPitchTransposeEnabled = coordinator.fileEngine.isPitchTransposeEnabled
        if state.loadedFile == nil {
            loopState.clear()
        }
        if !isSeeking {
            currentTime = state.loadedFile == nil ? 0 : coordinator.fileEngine.currentTime
        }
        updatePositionTimer(isFileMode: isFileMode)
    }

    func handleEvent(_ event: AudioFilePlaybackEvent) {
        switch event {
        case .stateChanged, .playbackFinished:
            break

        case .outputDeviceReconfigured(let outputDevice):
            onClearError?()
            if let onOutputDeviceReconfigured {
                onOutputDeviceReconfigured(outputDevice)
            } else {
                onStatusNotice?(
                    PhaslitFormatting.formatReconfiguredNotice(
                        reason: .defaultOutputDeviceChanged,
                        outputDevice: outputDevice
                    )
                )
            }

        case .outputDeviceFallbackToSystemDefault(let unavailableDeviceUID, let fallbackDevice):
            onClearError?()
            if let onOutputDeviceFallback {
                onOutputDeviceFallback(unavailableDeviceUID, fallbackDevice)
            } else {
                onStatusNotice?(
                    PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: fallbackDevice)
                )
            }

        case .playbackError(let error):
            onStatusNotice?(nil)
            onPresentError?(error)
        }
        if case .playbackFinished = event {
            isSeeking = false
        }
        notifyStateChanged()
    }

    func shutdown() {
        positionTimer.stop()
        state = .idle
        currentTime = 0
        isSeeking = false
        loopState.clear()
    }

    // MARK: - Private Helpers

    private func applyLoopState(_ next: AudioFileLoopState, fileDuration: TimeInterval) throws {
        let range = loadedAudioFile == nil ? nil : next.activeRange(fileDuration: fileDuration)
        try coordinator.setFileLoopRange(range)
        loopState = next
        notifyStateChanged()
    }

    private func clampedPlaybackTime(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite else {
            return 0
        }
        return min(max(time, 0), playbackDuration)
    }

    private func updatePositionTimer(isFileMode: Bool) {
        if isFileMode && state.isPlaying {
            positionTimer.start(interval: pollingInterval) { [weak self] in
                self?.pollPlaybackPosition(isFileMode: true)
            }
        } else {
            positionTimer.stop()
        }
    }

    private func notifyStateChanged() {
        if let onStateDidChange {
            onStateDidChange()
        } else {
            syncWithEngine(isFileMode: coordinator.mode == .filePlayback)
        }
    }
}

// MARK: - PhaslitViewModel File Playback Forwarding

extension PhaslitViewModel {
    package var filePlaybackState: AudioFilePlaybackState {
        filePlayback.state
    }

    package var playbackCurrentTime: TimeInterval {
        filePlayback.currentTime
    }

    package var isSeeking: Bool {
        filePlayback.isSeeking
    }

    package var filePlaybackRate: Float {
        filePlayback.playbackRate
    }

    package var loopState: AudioFileLoopState {
        filePlayback.loopState
    }

    package var loadedAudioFile: AudioFileMetadata? {
        filePlayback.loadedAudioFile
    }

    package var playbackDuration: TimeInterval {
        filePlayback.playbackDuration
    }

    package var playbackRate: Float {
        get { filePlayback.playbackRate }
        set { filePlayback.setPlaybackRate(newValue) }
    }

    package var isPlaybackRateDefault: Bool {
        filePlayback.isPlaybackRateDefault
    }

    package var formattedPlaybackRate: String {
        filePlayback.formattedPlaybackRate
    }

    package var filePitchTranspose: PitchTranspose {
        get { filePlayback.pitchTranspose }
        set { filePlayback.setPitchTranspose(newValue) }
    }

    package var isFilePitchTransposeEnabled: Bool {
        get { filePlayback.isPitchTransposeEnabled }
        set { filePlayback.setPitchTransposeEnabled(newValue) }
    }

    package var filePitchTransposeSemitones: Int {
        get { filePlayback.pitchTranspose.semitones }
        set { filePlayback.setPitchTranspose(semitones: newValue) }
    }

    package var isFilePitchTransposeDefault: Bool {
        filePlayback.isPitchTransposeDefault
    }

    package var formattedFilePitchTranspose: String {
        filePlayback.formattedPitchTranspose
    }

    package var loopPointA: TimeInterval? {
        filePlayback.loopPointA
    }

    package var loopPointB: TimeInterval? {
        filePlayback.loopPointB
    }

    package var isLoopEnabled: Bool {
        filePlayback.isLoopEnabled
    }

    package var configuredLoopRange: AudioFileLoopRange? {
        filePlayback.configuredLoopRange
    }

    package var activeLoopRange: AudioFileLoopRange? {
        filePlayback.activeLoopRange
    }

    package var canToggleLoop: Bool {
        filePlayback.canToggleLoop
    }

    package var isPlaybackPositionTimerActive: Bool {
        filePlayback.isPositionTimerActive
    }

    package func loadAudioFile(at url: URL) {
        filePlayback.loadAudioFile(at: url)
    }

    package func playFile() {
        filePlayback.playFile()
    }

    package func pauseFile() {
        filePlayback.pauseFile()
    }

    package func stopFile() {
        filePlayback.stopFile()
    }

    package func toggleFilePlayback() {
        filePlayback.toggleFilePlayback()
    }

    package func returnToStart() {
        filePlayback.returnToStart()
    }

    package func beginSeeking() {
        filePlayback.beginSeeking()
    }

    package func updateSeekingPreview(_ time: TimeInterval) {
        filePlayback.updateSeekingPreview(time)
    }

    package func endSeeking(at time: TimeInterval) {
        filePlayback.endSeeking(at: time)
    }

    package func seekFile(by delta: TimeInterval) {
        filePlayback.seekFile(by: delta)
    }

    package func seekFile(to time: TimeInterval) {
        filePlayback.seekFile(to: time)
    }

    package func setPlaybackRate(_ rate: Float) {
        filePlayback.setPlaybackRate(rate)
    }

    package func resetPlaybackRate() {
        filePlayback.resetPlaybackRate()
    }

    package func stepPlaybackRate(by delta: Float) {
        filePlayback.stepPlaybackRate(by: delta)
    }

    package func setFilePitchTransposeEnabled(_ enabled: Bool) {
        filePlayback.setPitchTransposeEnabled(enabled)
    }

    package func setFilePitchTranspose(_ transpose: PitchTranspose) {
        filePlayback.setPitchTranspose(transpose)
    }

    package func setFilePitchTranspose(semitones: Int) {
        filePlayback.setPitchTranspose(semitones: semitones)
    }

    package func resetFilePitchTranspose() {
        filePlayback.resetPitchTranspose()
    }

    package func stepFilePitchTranspose(by delta: Int) {
        filePlayback.stepPitchTranspose(by: delta)
    }

    package func setLoopPointA(at time: TimeInterval? = nil) {
        filePlayback.setLoopPointA(at: time)
    }

    package func setLoopPointB(at time: TimeInterval? = nil) {
        filePlayback.setLoopPointB(at: time)
    }

    package func nudgeLoopPointA(by delta: TimeInterval) {
        filePlayback.nudgeLoopPointA(by: delta)
    }

    package func nudgeLoopPointB(by delta: TimeInterval) {
        filePlayback.nudgeLoopPointB(by: delta)
    }

    package func setLoopEnabled(_ enabled: Bool) {
        filePlayback.setLoopEnabled(enabled)
    }

    package func toggleLoopEnabled() {
        filePlayback.toggleLoopEnabled()
    }

    package func clearLoopPoints() {
        filePlayback.clearLoopPoints()
    }

    package func jumpToLoopPointA() {
        filePlayback.jumpToLoopPointA()
    }

    /// Refreshes `playbackCurrentTime` from the engine while a file is playing and not being scrubbed.
    package func pollPlaybackPosition() {
        filePlayback.pollPlaybackPosition(isFileMode: inputMode == .filePlayback)
    }

    package func handleFileEvent(_ event: AudioFilePlaybackEvent) {
        filePlayback.handleEvent(event)
    }
}
