import AVFAudio
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP

/// `AVAudioEngine` based file playback backend.
///
/// Graph: `AVAudioPlayerNode` → `AVAudioMixerNode` (channel / sample-rate conversion to the stereo processing
/// format) → `SpatialIsolationAudioUnit` → `AVAudioUnitTimePitch` (independent variable-speed playback and
/// ±12-semitone pitch transposition; bypassed at `1.0x` when transposition is disabled) → main mixer → output.
package final class AVAudioFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    typealias OfflineRenderResult = AudioFileOfflineRenderResult

    struct LongLoopContext {
        let loopFrames: AudioFileLoopFrames
        let headBuffer: AVAudioPCMBuffer
        let tailBuffer: AVAudioPCMBuffer
        let middleStartFrame: AVAudioFramePosition
        let middleFrameCount: AVAudioFrameCount
    }

    package static let defaultMaxBufferedLoopDuration: TimeInterval = 10.0
    package static let defaultReconfigurationDebounceInterval: TimeInterval = 0.15

    let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?
    let manualRendering: ManualRenderingConfiguration?
    let managesOutputDevice: Bool
    let outputDeviceCatalog: any AudioOutputDeviceCataloging
    let outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory
    let isOutputDeviceAlive: @Sendable (AudioDeviceID) -> Bool
    let outputDeviceApplier: AVAudioFilePlaybackGraph.OutputDeviceApplier
    let reconfigurationDebounceInterval: TimeInterval
    let maxBufferedLoopDuration: TimeInterval
    let completionQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.audio-file-playback")

    let lock = NSLock()
    var currentDSPConfiguration: DSPConfiguration
    var currentOutputDeviceSelection: AudioOutputDeviceSelection
    var activeOutputDevice: AudioOutputDevice?
    var outputDeviceObserver: (any AudioOutputDeviceObserving)?
    var file: AVAudioFile?
    var graph: AVAudioFilePlaybackGraph?
    var currentState: AudioFilePlaybackState = .idle
    var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?
    var playbackGeneration: UInt64 = 0
    var reconfigurationGeneration: UInt64 = 0
    var pendingReconfigurationWorkItem: DispatchWorkItem?
    var scheduledStartFrame: AVAudioFramePosition = 0
    var pausedFrame: AVAudioFramePosition = 0
    var currentPlaybackRate: Float = AudioFilePlaybackSpeed.defaultRate
    var currentPitchTranspose: PitchTranspose = .zero
    var isCurrentPitchTransposeEnabled: Bool = false
    var currentLoopRange: AudioFileLoopRange?
    var activeLoopFrames: AudioFileLoopFrames?
    var longLoopContext: LongLoopContext?

    package init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessorFactory: @escaping @Sendable (Double) -> (any StereoSpectralProcessor)? = { _ in nil },
        manualRendering: ManualRenderingConfiguration? = nil,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault,
        outputDeviceCatalog: any AudioOutputDeviceCataloging = CoreAudioOutputDeviceCatalog(),
        outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory = CoreAudioOutputDeviceObserverFactory(),
        isOutputDeviceAlive: @escaping @Sendable (AudioDeviceID) -> Bool = CoreAudioHAL.isDeviceAlive,
        reconfigurationDebounceInterval: TimeInterval =
            AVAudioFilePlaybackBackend.defaultReconfigurationDebounceInterval,
        maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.currentOutputDeviceSelection = outputDeviceSelection
        self.spectralProcessorFactory = { _, sampleRate in spectralProcessorFactory(sampleRate) }
        self.manualRendering = manualRendering
        self.managesOutputDevice = manualRendering == nil
        self.outputDeviceCatalog = outputDeviceCatalog
        self.outputDeviceObserverFactory = outputDeviceObserverFactory
        self.isOutputDeviceAlive = isOutputDeviceAlive
        self.outputDeviceApplier = { outputNode, deviceID in
            try AVAudioFilePlaybackGraph.applyOutputDevice(deviceID, to: outputNode)
        }
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.maxBufferedLoopDuration = max(0, maxBufferedLoopDuration)
    }

    package init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        configuredSpectralProcessorFactory:
            @escaping @Sendable (DSPConfiguration, Double) ->
            (any StereoSpectralProcessor)?,
        manualRendering: ManualRenderingConfiguration? = nil,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault,
        outputDeviceCatalog: any AudioOutputDeviceCataloging = CoreAudioOutputDeviceCatalog(),
        outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory = CoreAudioOutputDeviceObserverFactory(),
        isOutputDeviceAlive: @escaping @Sendable (AudioDeviceID) -> Bool = CoreAudioHAL.isDeviceAlive,
        reconfigurationDebounceInterval: TimeInterval =
            AVAudioFilePlaybackBackend.defaultReconfigurationDebounceInterval,
        maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.currentOutputDeviceSelection = outputDeviceSelection
        self.spectralProcessorFactory = configuredSpectralProcessorFactory
        self.manualRendering = manualRendering
        self.managesOutputDevice = manualRendering == nil
        self.outputDeviceCatalog = outputDeviceCatalog
        self.outputDeviceObserverFactory = outputDeviceObserverFactory
        self.isOutputDeviceAlive = isOutputDeviceAlive
        self.outputDeviceApplier = { outputNode, deviceID in
            try AVAudioFilePlaybackGraph.applyOutputDevice(deviceID, to: outputNode)
        }
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.maxBufferedLoopDuration = max(0, maxBufferedLoopDuration)
    }

    /// Test-only initializer allowing output device resolution, application, and HAL observation
    /// to be verified deterministically on top of an offline `AVAudioEngine` without hardware I/O.
    internal init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        configuredSpectralProcessorFactory:
            @escaping @Sendable (DSPConfiguration, Double) ->
            (any StereoSpectralProcessor)? = { _, _ in nil },
        manualRendering: ManualRenderingConfiguration?,
        managesOutputDevice: Bool,
        outputDeviceSelection: AudioOutputDeviceSelection = .systemDefault,
        outputDeviceCatalog: any AudioOutputDeviceCataloging = CoreAudioOutputDeviceCatalog(),
        outputDeviceObserverFactory: any AudioOutputDeviceObserverFactory = NoOpAudioOutputDeviceObserverFactory(),
        isOutputDeviceAlive: @escaping @Sendable (AudioDeviceID) -> Bool = { _ in true },
        outputDeviceApplier: @escaping AVAudioFilePlaybackGraph.OutputDeviceApplier = { outputNode, deviceID in
            try AVAudioFilePlaybackGraph.applyOutputDevice(deviceID, to: outputNode)
        },
        reconfigurationDebounceInterval: TimeInterval = 0.01,
        maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.currentOutputDeviceSelection = outputDeviceSelection
        self.spectralProcessorFactory = configuredSpectralProcessorFactory
        self.manualRendering = manualRendering
        self.managesOutputDevice = managesOutputDevice
        self.outputDeviceCatalog = outputDeviceCatalog
        self.outputDeviceObserverFactory = outputDeviceObserverFactory
        self.isOutputDeviceAlive = isOutputDeviceAlive
        self.outputDeviceApplier = outputDeviceApplier
        self.reconfigurationDebounceInterval = max(0, reconfigurationDebounceInterval)
        self.maxBufferedLoopDuration = max(0, maxBufferedLoopDuration)
    }

    deinit {
        pendingReconfigurationWorkItem?.cancel()
        outputDeviceObserver?.stop()
        graph?.dismantle()
    }

    // MARK: - AudioFilePlaybackBackend

    package var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    package var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard let file else {
            return 0
        }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else {
            return 0
        }
        return Double(currentFrameLocked(file: file)) / sampleRate
    }

    package var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentPlaybackRate
    }

    package var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return currentPitchTranspose
    }

    package var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCurrentPitchTransposeEnabled
    }

    package var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return currentLoopRange
    }

    package var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return currentDSPConfiguration
    }

    package var outputDeviceSelection: AudioOutputDeviceSelection {
        lock.lock()
        defer { lock.unlock() }
        return currentOutputDeviceSelection
    }

    package var latencyMetrics: FilePlaybackLatencyMetrics? {
        lock.lock()
        defer { lock.unlock() }
        guard currentState.isPlaying, let graph else {
            return nil
        }
        let sampleRate = graph.processingFormat.sampleRate
        let dspLatency = graph.effect.latency
        let isBypassed = graph.timePitch.bypass
        let timePitchLatency = isBypassed ? 0.0 : graph.timePitch.latency
        let outputPresentationLatency = manualRendering != nil ? 0.0 : graph.engine.outputNode.presentationLatency
        return AudioLatencyCalculator.filePlaybackMetrics(
            fftSize: graph.dspConfiguration.fftSize,
            sampleRate: sampleRate,
            dspLatencySeconds: dspLatency,
            timePitchLatencySeconds: timePitchLatency,
            isTimePitchBypassed: isBypassed,
            outputPresentationLatencySeconds: outputPresentationLatency
        )
    }

    package func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    package func loadFile(at url: URL) throws -> AudioFileMetadata {
        let loaded = try AudioFileValidator.openAudioFile(at: url)
        let metadata = loaded.metadata

        return transact { events in
            cancelPendingReconfigurationLocked()
            stopOutputDeviceObserverLocked()
            detachGraphLocked()
            activeOutputDevice = nil
            playbackGeneration &+= 1
            file = loaded.file
            pausedFrame = 0
            scheduledStartFrame = 0
            currentLoopRange = nil
            activeLoopFrames = nil
            longLoopContext = nil
            setStateLocked(.stopped(file: metadata), events: &events)
            return metadata
        }
    }

    package func play() throws {
        try transactThrowing { events in
            guard let file, let metadata = currentState.loadedFile else {
                throw AudioFilePlaybackError.noFileLoaded
            }
            if currentState.isPlaying {
                return
            }

            cancelPendingReconfigurationLocked()
            do {
                let startFrame = resolvedPlayStartFrameLocked(file: file)
                let fallback = try startPlaybackLocked(file: file, from: startFrame)
                if let fallback {
                    events.append(
                        .outputDeviceFallbackToSystemDefault(
                            unavailableDeviceUID: fallback.unavailableDeviceUID,
                            fallbackDevice: fallback.fallbackDevice
                        )
                    )
                }
                startOutputDeviceObserverLocked()
            } catch {
                stopOutputDeviceObserverLocked()
                detachGraphLocked()
                activeOutputDevice = nil
                throw error
            }
            setStateLocked(.playing(file: metadata, outputDevice: activeOutputDevice), events: &events)
        }
    }

    package func pause() {
        transact { events in
            guard case .playing(let metadata, _) = currentState, let file else {
                return
            }
            cancelPendingReconfigurationLocked()
            stopOutputDeviceObserverLocked()
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            activeLoopFrames = nil
            longLoopContext = nil
            activeOutputDevice = nil
            graph?.player.pause()
            graph?.engine.pause()
            setStateLocked(.paused(file: metadata), events: &events)
        }
    }

    package func stop() {
        transact { events in
            guard let metadata = currentState.loadedFile else {
                return
            }
            cancelPendingReconfigurationLocked()
            stopOutputDeviceObserverLocked()
            playbackGeneration &+= 1
            activeLoopFrames = nil
            longLoopContext = nil
            activeOutputDevice = nil
            if let graph {
                graph.player.stop()
                graph.engine.stop()
                graph.engine.reset()
                graph.resetHandle.requestReset()
            }
            pausedFrame = 0
            scheduledStartFrame = 0
            setStateLocked(.stopped(file: metadata), events: &events)
        }
    }

    package func seek(to time: TimeInterval) throws {
        try transactThrowing { events in
            guard let file, let metadata = currentState.loadedFile else {
                throw AudioFilePlaybackError.noFileLoaded
            }
            guard time.isFinite else {
                throw AudioFilePlaybackError.seekFailed(description: "invalid time \(time)")
            }
            let sampleRate = file.processingFormat.sampleRate
            let clampedTime = min(max(time, 0), metadata.duration)
            let targetFrame = min(max(AVAudioFramePosition((clampedTime * sampleRate).rounded()), 0), file.length)

            playbackGeneration &+= 1
            graph?.resetHandle.requestReset()

            if currentState.isPlaying {
                if let loopFrames = resolvedCurrentLoopFramesLocked(file: file) {
                    let startFrame = targetFrame >= loopFrames.endFrame ? loopFrames.startFrame : targetFrame
                    do {
                        _ = try startPlaybackLocked(file: file, from: startFrame)
                    } catch {
                        cancelPendingReconfigurationLocked()
                        stopOutputDeviceObserverLocked()
                        detachGraphLocked()
                        activeOutputDevice = nil
                        pausedFrame = startFrame
                        setStateLocked(.stopped(file: metadata), events: &events)
                        throw AudioFilePlaybackError.seekFailed(
                            description: AudioFilePlaybackError.wrap(error).localizedDescription
                        )
                    }
                    return
                }
                if targetFrame >= file.length {
                    finishPlaybackLocked(metadata: metadata, events: &events)
                    return
                }
                do {
                    _ = try startPlaybackLocked(file: file, from: targetFrame)
                } catch {
                    cancelPendingReconfigurationLocked()
                    stopOutputDeviceObserverLocked()
                    detachGraphLocked()
                    activeOutputDevice = nil
                    pausedFrame = targetFrame
                    setStateLocked(.stopped(file: metadata), events: &events)
                    throw AudioFilePlaybackError.seekFailed(
                        description: AudioFilePlaybackError.wrap(error).localizedDescription
                    )
                }
            } else {
                activeLoopFrames = nil
                longLoopContext = nil
                graph?.player.stop()
                pausedFrame = targetFrame
            }
        }
    }

    package func setPlaybackRate(_ rate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(rate)
        lock.lock()
        defer { lock.unlock() }
        guard clamped != currentPlaybackRate else {
            return
        }
        currentPlaybackRate = clamped
        graph?.applyTimePitch(
            rate: currentPlaybackRate,
            transpose: currentPitchTranspose,
            isTransposeEnabled: isCurrentPitchTransposeEnabled,
            isPlaying: currentState.isPlaying,
            triggerDeclickIfPlaying: true
        )
    }

    package func setPitchTranspose(_ transpose: PitchTranspose) {
        let sanitized = PitchTranspose(semitones: transpose.semitones)
        lock.lock()
        defer { lock.unlock() }
        guard sanitized != currentPitchTranspose else {
            return
        }
        currentPitchTranspose = sanitized
        graph?.applyTimePitch(
            rate: currentPlaybackRate,
            transpose: currentPitchTranspose,
            isTransposeEnabled: isCurrentPitchTransposeEnabled,
            isPlaying: currentState.isPlaying,
            triggerDeclickIfPlaying: true
        )
    }

    package func setPitchTransposeEnabled(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled != isCurrentPitchTransposeEnabled else {
            return
        }
        isCurrentPitchTransposeEnabled = enabled
        graph?.applyTimePitch(
            rate: currentPlaybackRate,
            transpose: currentPitchTranspose,
            isTransposeEnabled: isCurrentPitchTransposeEnabled,
            isPlaying: currentState.isPlaying,
            triggerDeclickIfPlaying: true
        )
    }

    package func setLoopRange(_ range: AudioFileLoopRange?) throws {
        try transactThrowing { events in
            guard let range else {
                let hadLoop = currentLoopRange != nil
                let resumeFrame = file.map { currentFrameLocked(file: $0) }
                currentLoopRange = nil
                activeLoopFrames = nil
                longLoopContext = nil
                guard hadLoop, currentState.isPlaying, let file, let metadata = currentState.loadedFile else {
                    return
                }
                let targetFrame = resumeFrame ?? 0
                if targetFrame >= file.length {
                    finishPlaybackLocked(metadata: metadata, events: &events)
                    return
                }
                _ = try startPlaybackLocked(file: file, from: targetFrame)
                return
            }

            guard let file, let metadata = currentState.loadedFile else {
                throw AudioFilePlaybackError.noFileLoaded
            }
            let validated: AudioFileLoopRange
            do {
                validated = try AudioFileLoopRange(
                    start: range.start,
                    end: range.end,
                    fileDuration: metadata.duration
                )
            } catch {
                throw AudioFilePlaybackError.wrap(error)
            }
            guard
                let loopFrames = AudioFileLoopTimeline.resolveLoopFrames(
                    range: validated,
                    sampleRate: file.processingFormat.sampleRate,
                    fileLength: file.length
                )
            else {
                throw AudioFilePlaybackError.invalidLoopRange(
                    .rangeTooShort(duration: validated.duration, minimumDuration: AudioFileLoopRange.minimumDuration)
                )
            }

            let previousLoopRange = currentLoopRange
            currentLoopRange = validated
            guard currentState.isPlaying, previousLoopRange != validated else {
                return
            }

            let nowFrame = currentFrameLocked(file: file)
            let startFrame = nowFrame >= loopFrames.endFrame ? loopFrames.startFrame : nowFrame
            do {
                _ = try startPlaybackLocked(file: file, from: startFrame)
            } catch {
                currentLoopRange = previousLoopRange
                throw error
            }
        }
    }

    package func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        guard configuration.supportsPerfectReconstruction else {
            throw AudioFilePlaybackError.engineSetupFailed(
                description:
                    "Invalid DSP configuration (fftSize: \(configuration.fftSize), hopSize: \(configuration.hopSize))"
            )
        }
        try transactThrowing { events in
            let previousConfiguration = currentDSPConfiguration
            guard configuration != previousConfiguration else {
                return
            }

            let wasPlaying = currentState.isPlaying
            let metadata = currentState.loadedFile
            let resumeFrame = file.map { currentFrameLocked(file: $0) } ?? pausedFrame

            currentDSPConfiguration = configuration

            guard let file, let metadata else {
                detachGraphLocked()
                return
            }

            if wasPlaying {
                cancelPendingReconfigurationLocked()
                if resolvedCurrentLoopFramesLocked(file: file) == nil, resumeFrame >= file.length {
                    detachGraphLocked()
                    finishPlaybackLocked(metadata: metadata, events: &events)
                    return
                }
                pausedFrame = resumeFrame
                playbackGeneration &+= 1
                detachGraphLocked()
                do {
                    let fallback = try startPlaybackLocked(file: file, from: resumeFrame)
                    if let fallback {
                        events.append(
                            .outputDeviceFallbackToSystemDefault(
                                unavailableDeviceUID: fallback.unavailableDeviceUID,
                                fallbackDevice: fallback.fallbackDevice
                            )
                        )
                    }
                    setStateLocked(.playing(file: metadata, outputDevice: activeOutputDevice), events: &events)
                } catch {
                    currentDSPConfiguration = previousConfiguration
                    stopOutputDeviceObserverLocked()
                    detachGraphLocked()
                    activeOutputDevice = nil
                    setStateLocked(.stopped(file: metadata), events: &events)
                    throw AudioFilePlaybackError.wrap(error)
                }
            } else if graph != nil {
                pausedFrame = resumeFrame
                playbackGeneration &+= 1
                detachGraphLocked()
            }
        }
    }

    package func setOutputDeviceSelection(_ selection: AudioOutputDeviceSelection) {
        transact { events in
            guard currentOutputDeviceSelection != selection else {
                return
            }
            currentOutputDeviceSelection = selection
            guard managesOutputDevice else {
                return
            }
            cancelPendingReconfigurationLocked()

            switch currentState {
            case .playing(let metadata, _):
                if isAlreadyAttachedToTargetDeviceLocked(selection) {
                    return
                }
                reconfigurePlaybackLocked(
                    metadata: metadata,
                    emitReconfiguredEvent: true,
                    events: &events
                )

            case .paused:
                // Dismantle the old graph so resuming with `play()` rebuilds on the newly selected device
                // while preserving `pausedFrame`, A-B loop range, playback speed, and pitch transpose.
                playbackGeneration &+= 1
                activeOutputDevice = nil
                detachGraphLocked()

            case .stopped, .idle:
                activeOutputDevice = nil
                detachGraphLocked()
            }
        }
    }

    private func isAlreadyAttachedToTargetDeviceLocked(
        _ selection: AudioOutputDeviceSelection
    ) -> Bool {
        guard let currentDevice = activeOutputDevice, isOutputDeviceAlive(currentDevice.id) else {
            return false
        }
        switch selection {
        case .device(let rawUID):
            let trimmed = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && currentDevice.uid == trimmed
        case .systemDefault:
            guard let latestDefault = try? outputDeviceCatalog.fetchDefaultOutputDevice() else {
                return false
            }
            return latestDefault.id == currentDevice.id && latestDefault.uid == currentDevice.uid
        }
    }

    package func releasePlaybackResources() {
        transact { events in
            guard let file, let metadata = currentState.loadedFile else {
                return
            }
            cancelPendingReconfigurationLocked()
            stopOutputDeviceObserverLocked()
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            activeLoopFrames = nil
            longLoopContext = nil
            activeOutputDevice = nil
            detachGraphLocked()
            if case .stopped = currentState {
                return
            }
            setStateLocked(.stopped(file: metadata), events: &events)
        }
    }

    package func unloadFile() {
        transact { events in
            cancelPendingReconfigurationLocked()
            stopOutputDeviceObserverLocked()
            playbackGeneration &+= 1
            detachGraphLocked()
            activeOutputDevice = nil
            file = nil
            pausedFrame = 0
            scheduledStartFrame = 0
            currentLoopRange = nil
            activeLoopFrames = nil
            longLoopContext = nil
            setStateLocked(.idle, events: &events)
        }
    }

    // MARK: - Offline Rendering

    /// Renders `frames` frames of the real `AVAudioEngine` graph. Requires `manualRendering` and active playback.
    func renderOffline(frames: Int) throws -> OfflineRenderResult {
        lock.lock()
        defer { lock.unlock() }
        guard let graph, let manualRendering else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "offline rendering is not active")
        }
        return try graph.renderOffline(frames: frames, maximumFrameCount: manualRendering.maximumFrameCount)
    }

    // MARK: - Transactions & State

    /// Runs `body` under the lock and delivers collected events to the handler after unlocking.
    func transact<T>(_ body: (inout [AudioFilePlaybackEvent]) -> T) -> T {
        var events: [AudioFilePlaybackEvent] = []
        lock.lock()
        let result = body(&events)
        let handler = eventHandler
        lock.unlock()
        for event in events {
            handler?(event)
        }
        return result
    }

    func transactThrowing<T>(_ body: (inout [AudioFilePlaybackEvent]) throws -> T) throws -> T {
        var events: [AudioFilePlaybackEvent] = []
        lock.lock()
        let outcome: Result<T, any Error>
        do {
            outcome = .success(try body(&events))
        } catch {
            outcome = .failure(error)
        }
        let handler = eventHandler
        lock.unlock()
        for event in events {
            handler?(event)
        }
        return try outcome.get()
    }

    func setStateLocked(_ newState: AudioFilePlaybackState, events: inout [AudioFilePlaybackEvent]) {
        guard newState != currentState else {
            return
        }
        currentState = newState
        events.append(.stateChanged(newState))
    }

    // MARK: - Position & Graph Lifecycle

    func currentFrameLocked(file: AVAudioFile) -> AVAudioFramePosition {
        guard case .playing = currentState else {
            return min(max(pausedFrame, 0), file.length)
        }
        guard let graph, let nodeTime = graph.player.lastRenderTime,
            nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid,
            let playerTime = graph.player.playerTime(forNodeTime: nodeTime), playerTime.sampleRate > 0
        else {
            return min(max(scheduledStartFrame, 0), file.length)
        }
        let elapsedSeconds = max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        let elapsedFrames = AVAudioFramePosition((elapsedSeconds * file.processingFormat.sampleRate).rounded())
        return AudioFileLoopTimeline.playbackFrame(
            scheduledStartFrame: scheduledStartFrame,
            elapsedFrames: elapsedFrames,
            fileLength: file.length,
            loop: activeLoopFrames
        )
    }

    func resolvedCurrentLoopFramesLocked(file: AVAudioFile) -> AudioFileLoopFrames? {
        guard let currentLoopRange else {
            return nil
        }
        return AudioFileLoopTimeline.resolveLoopFrames(
            range: currentLoopRange,
            sampleRate: file.processingFormat.sampleRate,
            fileLength: file.length
        )
    }

    func resolvedPlayStartFrameLocked(file: AVAudioFile) -> AVAudioFramePosition {
        if let loopFrames = resolvedCurrentLoopFramesLocked(file: file) {
            return pausedFrame >= loopFrames.endFrame ? loopFrames.startFrame : max(pausedFrame, 0)
        }
        return pausedFrame >= file.length ? 0 : max(pausedFrame, 0)
    }

    func ensureGraphLocked(
        for file: AVAudioFile,
        outputDeviceID: AudioDeviceID?
    ) throws -> AVAudioFilePlaybackGraph {
        if let graph {
            return graph
        }
        let built = try AVAudioFilePlaybackGraph.build(
            for: file,
            playbackRate: currentPlaybackRate,
            pitchTranspose: currentPitchTranspose,
            isPitchTransposeEnabled: isCurrentPitchTransposeEnabled,
            dspConfiguration: currentDSPConfiguration,
            manualRendering: manualRendering,
            outputDeviceID: managesOutputDevice ? outputDeviceID : nil,
            applyOutputDevice: managesOutputDevice,
            observeConfigurationChanges: managesOutputDevice,
            outputDeviceApplier: outputDeviceApplier,
            spectralProcessorFactory: spectralProcessorFactory,
            onConfigurationChange: { [weak self] engineID in
                guard let self else {
                    return
                }
                completionQueue.async { [weak self] in
                    self?.handleConfigurationChange(engineID: engineID)
                }
            }
        )
        graph = built
        return built
    }

    func detachGraphLocked() {
        guard let graph else {
            return
        }
        self.graph = nil
        graph.dismantle()
    }
}
