import AVFAudio
import Foundation
import PhaslitDSP

/// Manages loading and playback of one local audio file through the Phaslit DSP graph.
///
/// Thin, thread-safe facade over an `AudioFilePlaybackBackend` (`AVAudioFilePlaybackBackend` by default).
public final class AudioFilePlaybackEngine: @unchecked Sendable {
    private let backend: any AudioFilePlaybackBackend

    public init(backend: any AudioFilePlaybackBackend = AVAudioFilePlaybackBackend()) {
        self.backend = backend
    }

    /// Creates an engine whose playback graph runs `SpatialIsolationProcessor` connected lock-free to `parameterStore`.
    public convenience init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        parameterStore: SpatialParameterStore,
        smoothingFactor: Float = SpatialIsolationProcessor.defaultSmoothingFactor,
        spectrumBuffer: SpatialSpectrumBuffer? = nil
    ) {
        self.init(
            backend: AVAudioFilePlaybackBackend(
                dspConfiguration: dspConfiguration,
                spectralProcessorFactory: { sampleRate in
                    let analyzer = spectrumBuffer.map {
                        SpatialSpectrumAnalyzer(
                            fftSize: dspConfiguration.fftSize,
                            sampleRate: sampleRate,
                            buffer: $0
                        )
                    }
                    return SpatialIsolationProcessor(
                        parameterStore: parameterStore,
                        smoothingFactor: smoothingFactor,
                        spectrumAnalyzer: analyzer
                    )
                }
            )
        )
    }

    deinit {
        backend.setEventHandler(nil)
        backend.unloadFile()
    }

    public var state: AudioFilePlaybackState {
        backend.state
    }

    public var loadedFile: AudioFileMetadata? {
        backend.state.loadedFile
    }

    /// Current playback position in seconds.
    public var currentTime: TimeInterval {
        backend.currentTime
    }

    /// Duration of the loaded file in seconds (`0` when no file is loaded).
    public var duration: TimeInterval {
        backend.state.loadedFile?.duration ?? 0
    }

    public func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        backend.setEventHandler(handler)
    }

    /// Validates and loads `url`. On failure any previously loaded file keeps playing/loaded.
    @discardableResult
    public func loadFile(at url: URL) throws -> AudioFileMetadata {
        try backend.loadFile(at: url)
    }

    public func play() throws {
        try backend.play()
    }

    public func pause() {
        backend.pause()
    }

    /// Stops playback and rewinds to the start while keeping the file loaded.
    public func stop() {
        backend.stop()
    }

    public func seek(to time: TimeInterval) throws {
        try backend.seek(to: time)
    }

    /// Stops playback and releases audio I/O resources while preserving the loaded file.
    public func releasePlaybackResources() {
        backend.releasePlaybackResources()
    }

    public func unloadFile() {
        backend.unloadFile()
    }
}

/// Offline rendering configuration that runs the full `AVAudioEngine` graph without audio hardware.
public struct ManualRenderingConfiguration: Equatable, Sendable {
    public var sampleRate: Double
    public var maximumFrameCount: AVAudioFrameCount

    public init(sampleRate: Double = 48_000, maximumFrameCount: AVAudioFrameCount = 4_096) {
        self.sampleRate = sampleRate
        self.maximumFrameCount = maximumFrameCount
    }
}

/// `AVAudioEngine` based file playback backend.
///
/// Graph: `AVAudioPlayerNode` → `AVAudioMixerNode` (channel / sample-rate conversion to the stereo processing
/// format) → `AVAudioUnitTimePitch` (bypassed, reserved for variable-speed playback) →
/// `SpatialIsolationAudioUnit` → main mixer → output.
public final class AVAudioFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private struct Graph {
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let resetHandle: PipelineResetHandle
        let processingFormat: AVAudioFormat
        let configurationObserver: (any NSObjectProtocol)?
    }

    private let dspConfiguration: DSPConfiguration
    private let spectralProcessorFactory: @Sendable (Double) -> (any StereoSpectralProcessor)?
    private let manualRendering: ManualRenderingConfiguration?
    private let outputDeviceProvider: @Sendable () -> AudioOutputDevice?
    private let completionQueue = DispatchQueue(label: "dev.phaslit.audio-file-playback")

    private let lock = NSLock()
    private var file: AVAudioFile?
    private var graph: Graph?
    private var currentState: AudioFilePlaybackState = .idle
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?
    private var playbackGeneration: UInt64 = 0
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var pausedFrame: AVAudioFramePosition = 0

    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessorFactory: @escaping @Sendable (Double) -> (any StereoSpectralProcessor)? = { _ in nil },
        manualRendering: ManualRenderingConfiguration? = nil,
        outputDeviceProvider: @escaping @Sendable () -> AudioOutputDevice? = {
            try? CoreAudioHAL.defaultOutputDevice()
        }
    ) {
        self.dspConfiguration = dspConfiguration
        self.spectralProcessorFactory = spectralProcessorFactory
        self.manualRendering = manualRendering
        self.outputDeviceProvider = outputDeviceProvider
    }

    deinit {
        if let graph {
            Self.dismantle(graph)
        }
    }

    // MARK: - AudioFilePlaybackBackend

    public var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    public var currentTime: TimeInterval {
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

    public func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    public func loadFile(at url: URL) throws -> AudioFileMetadata {
        let loaded = try Self.openAudioFile(at: url)
        let metadata = loaded.metadata

        return transact { events in
            detachGraphLocked()
            playbackGeneration &+= 1
            file = loaded.file
            pausedFrame = 0
            scheduledStartFrame = 0
            setStateLocked(.stopped(file: metadata), events: &events)
            return metadata
        }
    }

    public func play() throws {
        try transactThrowing { events in
            guard let file, let metadata = currentState.loadedFile else {
                throw AudioFilePlaybackError.noFileLoaded
            }
            if currentState.isPlaying {
                return
            }

            do {
                let startFrame = pausedFrame >= file.length ? 0 : pausedFrame
                try startPlaybackLocked(file: file, from: startFrame)
            } catch {
                detachGraphLocked()
                throw error
            }
            setStateLocked(.playing(file: metadata, outputDevice: outputDeviceLocked()), events: &events)
        }
    }

    public func pause() {
        transact { events in
            guard case .playing(let metadata, _) = currentState, let file else {
                return
            }
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            graph?.player.pause()
            graph?.engine.pause()
            setStateLocked(.paused(file: metadata), events: &events)
        }
    }

    public func stop() {
        transact { events in
            guard let metadata = currentState.loadedFile else {
                return
            }
            playbackGeneration &+= 1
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

    public func seek(to time: TimeInterval) throws {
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
                if targetFrame >= file.length {
                    finishPlaybackLocked(metadata: metadata, events: &events)
                    return
                }
                do {
                    try startPlaybackLocked(file: file, from: targetFrame)
                } catch {
                    detachGraphLocked()
                    pausedFrame = targetFrame
                    setStateLocked(.stopped(file: metadata), events: &events)
                    throw AudioFilePlaybackError.seekFailed(
                        description: AudioFilePlaybackError.wrap(error).localizedDescription
                    )
                }
            } else {
                graph?.player.stop()
                pausedFrame = targetFrame
            }
        }
    }

    public func releasePlaybackResources() {
        transact { events in
            guard let file, let metadata = currentState.loadedFile else {
                return
            }
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            detachGraphLocked()
            if case .stopped = currentState {
                return
            }
            setStateLocked(.stopped(file: metadata), events: &events)
        }
    }

    public func unloadFile() {
        transact { events in
            playbackGeneration &+= 1
            detachGraphLocked()
            file = nil
            pausedFrame = 0
            scheduledStartFrame = 0
            setStateLocked(.idle, events: &events)
        }
    }

    // MARK: - Offline Rendering

    /// Planar stereo samples produced by `renderOffline(frames:)`.
    struct OfflineRenderResult {
        var left: [Float]
        var right: [Float]
        var sampleRate: Double
    }

    /// Renders `frames` frames of the real `AVAudioEngine` graph. Requires `manualRendering` and active playback.
    func renderOffline(frames: Int) throws -> OfflineRenderResult {
        lock.lock()
        defer { lock.unlock() }
        guard let graph, let manualRendering else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "offline rendering is not active")
        }
        let format = graph.processingFormat
        let chunkCapacity = AVAudioFrameCount(manualRendering.maximumFrameCount)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "render buffer allocation failed")
        }

        var result = OfflineRenderResult(left: [], right: [], sampleRate: format.sampleRate)
        result.left.reserveCapacity(frames)
        result.right.reserveCapacity(frames)
        var remaining = frames
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, Int(chunkCapacity)))
            let status = try graph.engine.renderOffline(count, to: chunk)
            switch status {
            case .success:
                break
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                continue
            case .error:
                throw AudioFilePlaybackError.engineSetupFailed(description: "offline render failed")
            @unknown default:
                throw AudioFilePlaybackError.engineSetupFailed(description: "offline render failed")
            }
            let produced = Int(chunk.frameLength)
            guard produced > 0, let channels = chunk.floatChannelData else {
                break
            }
            result.left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: produced))
            result.right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: produced))
            remaining -= produced
        }
        return result
    }

    // MARK: - Transactions & State

    /// Runs `body` under the lock and delivers collected events to the handler after unlocking.
    private func transact<T>(_ body: (inout [AudioFilePlaybackEvent]) -> T) -> T {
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

    private func transactThrowing<T>(_ body: (inout [AudioFilePlaybackEvent]) throws -> T) throws -> T {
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

    private func setStateLocked(_ newState: AudioFilePlaybackState, events: inout [AudioFilePlaybackEvent]) {
        guard newState != currentState else {
            return
        }
        currentState = newState
        events.append(.stateChanged(newState))
    }

    private func outputDeviceLocked() -> AudioOutputDevice? {
        guard manualRendering == nil, let graph, let device = outputDeviceProvider() else {
            return nil
        }
        return AudioOutputDevice(
            id: device.id,
            uid: device.uid,
            name: device.name,
            sampleRate: graph.processingFormat.sampleRate
        )
    }

    // MARK: - Position

    private func currentFrameLocked(file: AVAudioFile) -> AVAudioFramePosition {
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
        let elapsedFrames = AVAudioFramePosition(elapsedSeconds * file.processingFormat.sampleRate)
        return min(max(scheduledStartFrame + elapsedFrames, 0), file.length)
    }

    // MARK: - Graph Construction

    private func ensureGraphLocked(for file: AVAudioFile) throws -> Graph {
        if let graph {
            return graph
        }
        let built = try buildGraph(for: file)
        graph = built
        return built
    }

    private func buildGraph(for file: AVAudioFile) throws -> Graph {
        let engine = AVAudioEngine()
        let sampleRate: Double
        if let manualRendering {
            sampleRate = manualRendering.sampleRate
        } else {
            sampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        }
        guard sampleRate.isFinite, sampleRate > 0,
            let processingFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            )
        else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "output sample rate \(sampleRate)")
        }

        let player = AVAudioPlayerNode()
        let mixer = AVAudioMixerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = 1.0
        timePitch.pitch = 0.0
        timePitch.bypass = true
        let (effect, resetHandle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: dspConfiguration,
            spectralProcessorFactory: spectralProcessorFactory
        )

        engine.attach(player)
        engine.attach(mixer)
        engine.attach(timePitch)
        engine.attach(effect)

        if let manualRendering {
            do {
                try engine.enableManualRenderingMode(
                    .offline,
                    format: processingFormat,
                    maximumFrameCount: manualRendering.maximumFrameCount
                )
            } catch {
                throw AudioFilePlaybackError.engineSetupFailed(description: error.localizedDescription)
            }
        }

        engine.connect(player, to: mixer, format: file.processingFormat)
        engine.connect(mixer, to: timePitch, format: processingFormat)
        engine.connect(timePitch, to: effect, format: processingFormat)
        engine.connect(effect, to: engine.mainMixerNode, format: processingFormat)
        if manualRendering != nil {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: processingFormat)
        }

        var observer: (any NSObjectProtocol)?
        if manualRendering == nil {
            let engineID = ObjectIdentifier(engine)
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let self else {
                    return
                }
                completionQueue.async { [weak self] in
                    self?.handleConfigurationChange(engineID: engineID)
                }
            }
        }

        return Graph(
            engine: engine,
            player: player,
            resetHandle: resetHandle,
            processingFormat: processingFormat,
            configurationObserver: observer
        )
    }

    private static func dismantle(_ graph: Graph) {
        if let observer = graph.configurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        graph.player.stop()
        graph.engine.stop()
        graph.engine.reset()
    }

    private func detachGraphLocked() {
        guard let graph else {
            return
        }
        self.graph = nil
        Self.dismantle(graph)
    }

    // MARK: - Playback

    private func startEngineLocked(_ graph: Graph) throws {
        guard !graph.engine.isRunning else {
            return
        }
        do {
            graph.engine.prepare()
            try graph.engine.start()
        } catch {
            throw AudioFilePlaybackError.playbackStartFailed(description: error.localizedDescription)
        }
    }

    private func startPlaybackLocked(file: AVAudioFile, from frame: AVAudioFramePosition) throws {
        let graph = try ensureGraphLocked(for: file)
        try startEngineLocked(graph)
        graph.player.stop()
        schedulePlaybackLocked(graph: graph, file: file, from: frame)
        graph.player.play()
    }

    private func schedulePlaybackLocked(graph: Graph, file: AVAudioFile, from frame: AVAudioFramePosition) {
        playbackGeneration &+= 1
        let generation = playbackGeneration
        let remaining = AVAudioFrameCount(min(max(file.length - frame, 0), AVAudioFramePosition(UInt32.max)))
        let callbackType: AVAudioPlayerNodeCompletionCallbackType =
            manualRendering != nil ? .dataRendered : .dataPlayedBack
        scheduledStartFrame = frame
        graph.resetHandle.requestReset()
        graph.player.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: remaining,
            at: nil,
            completionCallbackType: callbackType
        ) { [weak self] _ in
            guard let self else {
                return
            }
            completionQueue.async { [weak self] in
                self?.handleSegmentCompleted(generation: generation)
            }
        }
    }

    private func finishPlaybackLocked(metadata: AudioFileMetadata, events: inout [AudioFilePlaybackEvent]) {
        playbackGeneration &+= 1
        if let graph {
            graph.player.stop()
            graph.engine.stop()
            graph.engine.reset()
            graph.resetHandle.requestReset()
        }
        pausedFrame = 0
        scheduledStartFrame = 0
        setStateLocked(.stopped(file: metadata), events: &events)
        events.append(.playbackFinished(file: metadata))
    }

    private func handleSegmentCompleted(generation: UInt64) {
        transact { events in
            guard generation == playbackGeneration, case .playing(let metadata, _) = currentState else {
                return
            }
            finishPlaybackLocked(metadata: metadata, events: &events)
        }
    }

    private func handleConfigurationChange(engineID: ObjectIdentifier) {
        transact { events in
            guard let graph, ObjectIdentifier(graph.engine) == engineID,
                let file, let metadata = currentState.loadedFile
            else {
                return
            }
            let wasPlaying = currentState.isPlaying
            let wasPaused = currentState.isPaused
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            detachGraphLocked()

            guard wasPlaying else {
                if wasPaused {
                    setStateLocked(.paused(file: metadata), events: &events)
                }
                return
            }
            do {
                try startPlaybackLocked(file: file, from: pausedFrame)
                let device = outputDeviceLocked()
                setStateLocked(.playing(file: metadata, outputDevice: device), events: &events)
                if let device {
                    events.append(.outputDeviceReconfigured(outputDevice: device))
                }
            } catch {
                detachGraphLocked()
                setStateLocked(.stopped(file: metadata), events: &events)
                events.append(.playbackError(AudioFilePlaybackError.wrap(error)))
            }
        }
    }

    // MARK: - File Validation

    private struct LoadedFile {
        let file: AVAudioFile
        let metadata: AudioFileMetadata
    }

    private static func openAudioFile(at url: URL) throws -> LoadedFile {
        let fileName = url.lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AudioFilePlaybackError.fileNotFound(fileName: fileName)
        }
        guard !isDirectory.boolValue else {
            throw AudioFilePlaybackError.unsupportedFormat(fileName: fileName, reason: "フォルダです")
        }
        let byteCount = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
        if byteCount == 0 {
            throw AudioFilePlaybackError.emptyAudioFile(fileName: fileName)
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioFilePlaybackError.unsupportedFormat(
                fileName: fileName,
                reason: "音声として読み込めません"
            )
        }

        let format = audioFile.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioFilePlaybackError.invalidAudioFormat(
                description: "\(format.sampleRate) Hz / \(format.channelCount) ch"
            )
        }
        if format.channelCount > 2, format.channelLayout == nil {
            throw AudioFilePlaybackError.unsupportedFormat(
                fileName: fileName,
                reason: "\(format.channelCount) ch のチャンネル配置が不明です"
            )
        }
        guard audioFile.length > 0 else {
            throw AudioFilePlaybackError.emptyAudioFile(fileName: fileName)
        }

        let metadata = AudioFileMetadata(
            url: url,
            fileName: fileName,
            duration: Double(audioFile.length) / format.sampleRate,
            sampleRate: format.sampleRate,
            channelCount: Int(format.channelCount),
            frameCount: audioFile.length,
            formatLabel: AudioFileMetadata.formatLabel(for: url)
        )
        return LoadedFile(file: audioFile, metadata: metadata)
    }
}
