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
                configuredSpectralProcessorFactory: { configuration, sampleRate in
                    let analyzer = spectrumBuffer.map {
                        SpatialSpectrumAnalyzer(
                            fftSize: configuration.fftSize,
                            sampleRate: sampleRate,
                            buffer: $0
                        )
                    }
                    return SpatialIsolationProcessor(
                        parameterStore: parameterStore,
                        smoothingFactor: smoothingFactor,
                        spectrumAnalyzer: analyzer,
                        fftSize: configuration.fftSize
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

    /// Pitch-preserving playback rate clamped to `AudioFilePlaybackSpeed.range`.
    public var playbackRate: Float {
        backend.playbackRate
    }

    /// Active A-B loop range, or `nil` when looping is disabled.
    public var loopRange: AudioFileLoopRange? {
        backend.loopRange
    }

    /// Active STFT / DSP configuration used by the playback graph.
    public var dspConfiguration: DSPConfiguration {
        backend.dspConfiguration
    }

    /// Current output pipeline latency metrics, or `nil` when playback is inactive.
    public var latencyMetrics: FilePlaybackLatencyMetrics? {
        backend.latencyMetrics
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

    /// Updates playback speed while preserving pitch. Values outside `AudioFilePlaybackSpeed.range` are clamped.
    public func setPlaybackRate(_ rate: Float) {
        backend.setPlaybackRate(rate)
    }

    /// Applies or clears (`nil`) the active A-B loop interval.
    public func setLoopRange(_ range: AudioFileLoopRange?) throws {
        try backend.setLoopRange(range)
    }

    /// Updates the STFT / DSP configuration and reinitializes the audio graph safely if active.
    public func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        try backend.updateDSPConfiguration(configuration)
    }

    /// Stops playback and releases audio I/O resources while preserving the loaded file.
    public func releasePlaybackResources() {
        backend.releasePlaybackResources()
    }

    public func unloadFile() {
        backend.unloadFile()
    }
}

/// Sample-accurate loop boundaries in the source file's frame coordinate space.
struct AudioFileLoopFrames: Equatable, Sendable {
    let startFrame: AVAudioFramePosition
    let endFrame: AVAudioFramePosition

    var length: AVAudioFramePosition {
        endFrame - startFrame
    }
}

/// Pure frame-mapping and boundary micro-fade helpers for A-B loop playback.
enum AudioFileLoopTimeline {
    /// Default raised-cosine edge fade duration (5 ms) to suppress loop seam pops.
    static let defaultMicroFadeDuration: TimeInterval = 0.005

    static func resolveLoopFrames(
        range: AudioFileLoopRange,
        sampleRate: Double,
        fileLength: AVAudioFramePosition
    ) -> AudioFileLoopFrames? {
        guard sampleRate.isFinite, sampleRate > 0, fileLength > 0 else {
            return nil
        }
        let startFrame = min(max(AVAudioFramePosition((range.start * sampleRate).rounded()), 0), fileLength)
        let endFrame = min(max(AVAudioFramePosition((range.end * sampleRate).rounded()), 0), fileLength)
        guard endFrame > startFrame else {
            return nil
        }
        return AudioFileLoopFrames(startFrame: startFrame, endFrame: endFrame)
    }

    /// Maps monotonic `elapsedFrames` rendered by `AVAudioPlayerNode` since `scheduledStartFrame` back to a file frame.
    static func playbackFrame(
        scheduledStartFrame: AVAudioFramePosition,
        elapsedFrames: AVAudioFramePosition,
        fileLength: AVAudioFramePosition,
        loop: AudioFileLoopFrames?
    ) -> AVAudioFramePosition {
        guard fileLength > 0 else {
            return 0
        }
        let clampedStart = min(max(scheduledStartFrame, 0), fileLength)
        let elapsed = max(0, elapsedFrames)
        guard let loop, loop.length > 0 else {
            return min(max(clampedStart + elapsed, 0), fileLength)
        }
        if clampedStart < loop.endFrame {
            let initialLead = loop.endFrame - clampedStart
            if elapsed < initialLead {
                return clampedStart + elapsed
            }
            let offsetInLoop = (elapsed - initialLead) % loop.length
            return loop.startFrame + offsetInLoop
        }
        let offsetInLoop = elapsed % loop.length
        return loop.startFrame + offsetInLoop
    }

    /// Computes a safe micro-fade frame count that never exceeds 25% of the segment length.
    static func fadeFrameCount(
        segmentLength: AVAudioFramePosition,
        sampleRate: Double,
        targetFadeDuration: TimeInterval = defaultMicroFadeDuration
    ) -> AVAudioFrameCount {
        guard segmentLength >= 4, sampleRate.isFinite, sampleRate > 0, targetFadeDuration > 0 else {
            return 0
        }
        let targetFrames = AVAudioFramePosition((targetFadeDuration * sampleRate).rounded())
        let maxSafeFrames = segmentLength / 4
        return AVAudioFrameCount(min(max(targetFrames, 1), maxSafeFrames))
    }

    /// Applies raised-cosine fade-in and/or fade-out ramps in place across all planar float channels of `buffer`.
    static func applyMicroFade(
        to buffer: AVAudioPCMBuffer,
        fadeInFrames: AVAudioFrameCount,
        fadeOutFrames: AVAudioFrameCount
    ) {
        let totalFrames = Int(buffer.frameLength)
        guard totalFrames > 0, let channelData = buffer.floatChannelData else {
            return
        }
        let channelCount = Int(buffer.format.channelCount)
        let fadeIn = min(Int(fadeInFrames), totalFrames)
        let fadeOut = min(Int(fadeOutFrames), totalFrames)

        if fadeIn > 0 {
            let denom = Float(fadeIn)
            for frame in 0..<fadeIn {
                let gain = 0.5 * (1.0 - cos(Float.pi * (Float(frame) + 0.5) / denom))
                for channel in 0..<channelCount {
                    channelData[channel][frame] *= gain
                }
            }
        }
        if fadeOut > 0 {
            let denom = Float(fadeOut)
            let start = totalFrames - fadeOut
            for index in 0..<fadeOut {
                let gain = 0.5 * (1.0 + cos(Float.pi * (Float(index) + 0.5) / denom))
                let frame = start + index
                for channel in 0..<channelCount {
                    channelData[channel][frame] *= gain
                }
            }
        }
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
/// format) → `AVAudioUnitTimePitch` (pitch-preserving variable-speed playback; bypassed at `1.0x`) →
/// `SpatialIsolationAudioUnit` → main mixer → output.
public final class AVAudioFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private struct Graph {
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let timePitch: AVAudioUnitTimePitch
        let effect: AVAudioUnitEffect
        let dspConfiguration: DSPConfiguration
        let resetHandle: PipelineResetHandle
        let processingFormat: AVAudioFormat
        let configurationObserver: (any NSObjectProtocol)?
    }

    private struct LongLoopContext {
        let loopFrames: AudioFileLoopFrames
        let headBuffer: AVAudioPCMBuffer
        let tailBuffer: AVAudioPCMBuffer
        let middleStartFrame: AVAudioFramePosition
        let middleFrameCount: AVAudioFrameCount
    }

    public static let defaultMaxBufferedLoopDuration: TimeInterval = 10.0

    private let spectralProcessorFactory: @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?
    private let manualRendering: ManualRenderingConfiguration?
    private let outputDeviceProvider: @Sendable () -> AudioOutputDevice?
    private let maxBufferedLoopDuration: TimeInterval
    private let completionQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.audio-file-playback")

    private let lock = NSLock()
    private var currentDSPConfiguration: DSPConfiguration
    private var file: AVAudioFile?
    private var graph: Graph?
    private var currentState: AudioFilePlaybackState = .idle
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?
    private var playbackGeneration: UInt64 = 0
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var pausedFrame: AVAudioFramePosition = 0
    private var currentPlaybackRate: Float = AudioFilePlaybackSpeed.defaultRate
    private var currentLoopRange: AudioFileLoopRange?
    private var activeLoopFrames: AudioFileLoopFrames?
    private var longLoopContext: LongLoopContext?

    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        spectralProcessorFactory: @escaping @Sendable (Double) -> (any StereoSpectralProcessor)? = { _ in nil },
        manualRendering: ManualRenderingConfiguration? = nil,
        outputDeviceProvider: @escaping @Sendable () -> AudioOutputDevice? = {
            try? CoreAudioHAL.defaultOutputDevice()
        },
        maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = { _, sampleRate in spectralProcessorFactory(sampleRate) }
        self.manualRendering = manualRendering
        self.outputDeviceProvider = outputDeviceProvider
        self.maxBufferedLoopDuration = max(0, maxBufferedLoopDuration)
    }

    public init(
        dspConfiguration: DSPConfiguration = DSPConfiguration(),
        configuredSpectralProcessorFactory:
            @escaping @Sendable (DSPConfiguration, Double) ->
            (any StereoSpectralProcessor)?,
        manualRendering: ManualRenderingConfiguration? = nil,
        outputDeviceProvider: @escaping @Sendable () -> AudioOutputDevice? = {
            try? CoreAudioHAL.defaultOutputDevice()
        },
        maxBufferedLoopDuration: TimeInterval = AVAudioFilePlaybackBackend.defaultMaxBufferedLoopDuration
    ) {
        self.currentDSPConfiguration = dspConfiguration
        self.spectralProcessorFactory = configuredSpectralProcessorFactory
        self.manualRendering = manualRendering
        self.outputDeviceProvider = outputDeviceProvider
        self.maxBufferedLoopDuration = max(0, maxBufferedLoopDuration)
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

    public var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentPlaybackRate
    }

    public var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return currentLoopRange
    }

    public var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return currentDSPConfiguration
    }

    public var latencyMetrics: FilePlaybackLatencyMetrics? {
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
            currentLoopRange = nil
            activeLoopFrames = nil
            longLoopContext = nil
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
                let startFrame = resolvedPlayStartFrameLocked(file: file)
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
            activeLoopFrames = nil
            longLoopContext = nil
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
            activeLoopFrames = nil
            longLoopContext = nil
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
                if let loopFrames = resolvedCurrentLoopFramesLocked(file: file) {
                    let startFrame = targetFrame >= loopFrames.endFrame ? loopFrames.startFrame : targetFrame
                    do {
                        try startPlaybackLocked(file: file, from: startFrame)
                    } catch {
                        detachGraphLocked()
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
                activeLoopFrames = nil
                longLoopContext = nil
                graph?.player.stop()
                pausedFrame = targetFrame
            }
        }
    }

    public func setPlaybackRate(_ rate: Float) {
        let clamped = AudioFilePlaybackSpeed.clamped(rate)
        lock.lock()
        defer { lock.unlock() }
        guard clamped != currentPlaybackRate else {
            return
        }
        currentPlaybackRate = clamped
        if let graph {
            applyPlaybackRateLocked(to: graph, triggerDeclickIfPlaying: true)
        }
    }

    public func setLoopRange(_ range: AudioFileLoopRange?) throws {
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
                try startPlaybackLocked(file: file, from: targetFrame)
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
                try startPlaybackLocked(file: file, from: startFrame)
            } catch {
                currentLoopRange = previousLoopRange
                throw error
            }
        }
    }

    public func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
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
                pausedFrame = resumeFrame
                playbackGeneration &+= 1
                detachGraphLocked()
                do {
                    try startPlaybackLocked(file: file, from: resumeFrame)
                    setStateLocked(.playing(file: metadata, outputDevice: outputDeviceLocked()), events: &events)
                } catch {
                    currentDSPConfiguration = previousConfiguration
                    detachGraphLocked()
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

    public func releasePlaybackResources() {
        transact { events in
            guard let file, let metadata = currentState.loadedFile else {
                return
            }
            pausedFrame = currentFrameLocked(file: file)
            playbackGeneration &+= 1
            activeLoopFrames = nil
            longLoopContext = nil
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
            currentLoopRange = nil
            activeLoopFrames = nil
            longLoopContext = nil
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
            sampleRate: graph.processingFormat.sampleRate,
            transportType: device.transportType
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
        let elapsedFrames = AVAudioFramePosition((elapsedSeconds * file.processingFormat.sampleRate).rounded())
        return AudioFileLoopTimeline.playbackFrame(
            scheduledStartFrame: scheduledStartFrame,
            elapsedFrames: elapsedFrames,
            fileLength: file.length,
            loop: activeLoopFrames
        )
    }

    private func resolvedCurrentLoopFramesLocked(file: AVAudioFile) -> AudioFileLoopFrames? {
        guard let currentLoopRange else {
            return nil
        }
        return AudioFileLoopTimeline.resolveLoopFrames(
            range: currentLoopRange,
            sampleRate: file.processingFormat.sampleRate,
            fileLength: file.length
        )
    }

    private func resolvedPlayStartFrameLocked(file: AVAudioFile) -> AVAudioFramePosition {
        if let loopFrames = resolvedCurrentLoopFramesLocked(file: file) {
            return pausedFrame >= loopFrames.endFrame ? loopFrames.startFrame : max(pausedFrame, 0)
        }
        return pausedFrame >= file.length ? 0 : max(pausedFrame, 0)
    }

    private func applyPlaybackRateLocked(to graph: Graph, triggerDeclickIfPlaying: Bool) {
        let shouldBypass = AudioFilePlaybackSpeed.isDefault(currentPlaybackRate)
        let bypassChanged = graph.timePitch.bypass != shouldBypass
        graph.timePitch.pitch = 0.0
        graph.timePitch.rate = currentPlaybackRate
        graph.timePitch.bypass = shouldBypass
        if triggerDeclickIfPlaying, currentState.isPlaying, bypassChanged {
            graph.resetHandle.requestDeclick()
        }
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
        timePitch.rate = currentPlaybackRate
        timePitch.pitch = 0.0
        timePitch.bypass = AudioFilePlaybackSpeed.isDefault(currentPlaybackRate)
        let activeDSPConfiguration = currentDSPConfiguration
        let (effect, resetHandle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: activeDSPConfiguration,
            spectralProcessorFactory: { [spectralProcessorFactory] sampleRate in
                spectralProcessorFactory(activeDSPConfiguration, sampleRate)
            }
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
            timePitch: timePitch,
            effect: effect,
            dspConfiguration: activeDSPConfiguration,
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
        applyPlaybackRateLocked(to: graph, triggerDeclickIfPlaying: false)
        try startEngineLocked(graph)
        graph.player.stop()
        try schedulePlaybackLocked(graph: graph, file: file, from: frame)
        graph.player.play()
    }

    private func schedulePlaybackLocked(graph: Graph, file: AVAudioFile, from frame: AVAudioFramePosition) throws {
        playbackGeneration &+= 1
        let generation = playbackGeneration
        activeLoopFrames = nil
        longLoopContext = nil
        graph.resetHandle.requestReset()

        if let loopFrames = resolvedCurrentLoopFramesLocked(file: file) {
            try scheduleLoopPlaybackLocked(
                graph: graph,
                file: file,
                from: frame,
                loopFrames: loopFrames,
                generation: generation
            )
            return
        }

        let remaining = AVAudioFrameCount(min(max(file.length - frame, 0), AVAudioFramePosition(UInt32.max)))
        let callbackType: AVAudioPlayerNodeCompletionCallbackType =
            manualRendering != nil ? .dataRendered : .dataPlayedBack
        scheduledStartFrame = frame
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

    private func scheduleLoopPlaybackLocked(
        graph: Graph,
        file: AVAudioFile,
        from requestedFrame: AVAudioFramePosition,
        loopFrames: AudioFileLoopFrames,
        generation: UInt64
    ) throws {
        let sampleRate = file.processingFormat.sampleRate
        let startFrame = requestedFrame >= loopFrames.endFrame ? loopFrames.startFrame : max(requestedFrame, 0)
        let maxBufferedFrames = AVAudioFramePosition((maxBufferedLoopDuration * sampleRate).rounded())
        let loopFadeFrames = AudioFileLoopTimeline.fadeFrameCount(
            segmentLength: loopFrames.length,
            sampleRate: sampleRate
        )

        // Open an independent reader handle so reading micro-fade / loop buffers never races with player I/O.
        let reader = try AVAudioFile(forReading: file.url, commonFormat: .pcmFormatFloat32, interleaved: false)

        // Pre-roll pass when starting before A or mid-way between A and B.
        if startFrame != loopFrames.startFrame, startFrame < loopFrames.endFrame {
            let leadLength = loopFrames.endFrame - startFrame
            let leadTailFade = AudioFileLoopTimeline.fadeFrameCount(segmentLength: leadLength, sampleRate: sampleRate)
            if leadLength <= maxBufferedFrames, leadLength <= AVAudioFramePosition(UInt32.max) {
                let leadBuffer = try Self.readPCMBuffer(
                    from: reader,
                    startingFrame: startFrame,
                    frameCount: AVAudioFrameCount(leadLength)
                )
                AudioFileLoopTimeline.applyMicroFade(to: leadBuffer, fadeInFrames: 0, fadeOutFrames: leadTailFade)
                graph.player.scheduleBuffer(leadBuffer, at: nil)
            } else {
                let bodyLength = leadLength - AVAudioFramePosition(leadTailFade)
                if bodyLength > 0 {
                    graph.player.scheduleSegment(
                        file,
                        startingFrame: startFrame,
                        frameCount: AVAudioFrameCount(min(bodyLength, AVAudioFramePosition(UInt32.max))),
                        at: nil
                    )
                }
                if leadTailFade > 0 {
                    let tailStart = loopFrames.endFrame - AVAudioFramePosition(leadTailFade)
                    let tailBuffer = try Self.readPCMBuffer(
                        from: reader,
                        startingFrame: tailStart,
                        frameCount: leadTailFade
                    )
                    AudioFileLoopTimeline.applyMicroFade(to: tailBuffer, fadeInFrames: 0, fadeOutFrames: leadTailFade)
                    graph.player.scheduleBuffer(tailBuffer, at: nil)
                }
            }
        }

        // Loop body: buffer + `.loops` for short/medium intervals; double-queued streaming segments for long intervals.
        if loopFrames.length <= maxBufferedFrames, loopFrames.length <= AVAudioFramePosition(UInt32.max) {
            let loopBuffer = try Self.readPCMBuffer(
                from: reader,
                startingFrame: loopFrames.startFrame,
                frameCount: AVAudioFrameCount(loopFrames.length)
            )
            AudioFileLoopTimeline.applyMicroFade(
                to: loopBuffer,
                fadeInFrames: loopFadeFrames,
                fadeOutFrames: loopFadeFrames
            )
            graph.player.scheduleBuffer(loopBuffer, at: nil, options: .loops)
        } else {
            let edgeFrames = max(AVAudioFrameCount(1), loopFadeFrames)
            let headBuffer = try Self.readPCMBuffer(
                from: reader,
                startingFrame: loopFrames.startFrame,
                frameCount: edgeFrames
            )
            AudioFileLoopTimeline.applyMicroFade(to: headBuffer, fadeInFrames: edgeFrames, fadeOutFrames: 0)

            let tailStart = loopFrames.endFrame - AVAudioFramePosition(edgeFrames)
            let tailBuffer = try Self.readPCMBuffer(
                from: reader,
                startingFrame: tailStart,
                frameCount: edgeFrames
            )
            AudioFileLoopTimeline.applyMicroFade(to: tailBuffer, fadeInFrames: 0, fadeOutFrames: edgeFrames)

            let middleStart = loopFrames.startFrame + AVAudioFramePosition(edgeFrames)
            let middleLength = max(0, tailStart - middleStart)
            let context = LongLoopContext(
                loopFrames: loopFrames,
                headBuffer: headBuffer,
                tailBuffer: tailBuffer,
                middleStartFrame: middleStart,
                middleFrameCount: AVAudioFrameCount(min(middleLength, AVAudioFramePosition(UInt32.max)))
            )
            longLoopContext = context
            // Pre-queue two full cycles so the next iteration is already lined up before the current tail finishes.
            enqueueLongLoopCycleLocked(graph: graph, file: file, context: context, generation: generation)
            enqueueLongLoopCycleLocked(graph: graph, file: file, context: context, generation: generation)
        }

        scheduledStartFrame = startFrame
        activeLoopFrames = loopFrames
    }

    private func enqueueLongLoopCycleLocked(
        graph: Graph,
        file: AVAudioFile,
        context: LongLoopContext,
        generation: UInt64
    ) {
        graph.player.scheduleBuffer(context.headBuffer, at: nil)
        if context.middleFrameCount > 0 {
            graph.player.scheduleSegment(
                file,
                startingFrame: context.middleStartFrame,
                frameCount: context.middleFrameCount,
                at: nil
            )
        }
        graph.player.scheduleBuffer(
            context.tailBuffer,
            at: nil,
            completionCallbackType: .dataRendered
        ) { [weak self] _ in
            guard let self else {
                return
            }
            completionQueue.async { [weak self] in
                self?.handleLongLoopCycleRendered(generation: generation)
            }
        }
    }

    private func handleLongLoopCycleRendered(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == playbackGeneration, currentState.isPlaying,
            let graph, let file, let context = longLoopContext
        else {
            return
        }
        enqueueLongLoopCycleLocked(graph: graph, file: file, context: context, generation: generation)
    }

    private static func readPCMBuffer(
        from file: AVAudioFile,
        startingFrame: AVAudioFramePosition,
        frameCount: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        let format = file.processingFormat
        guard frameCount > 0, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "loop buffer allocation failed")
        }
        file.framePosition = startingFrame

        let channelCount = Int(format.channelCount)
        guard let outputChannels = output.floatChannelData else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "loop buffer channel data unavailable")
        }
        guard
            let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: min(frameCount, 16_384)),
            let scratchChannels = scratch.floatChannelData
        else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "loop scratch buffer allocation failed")
        }

        var filled: AVAudioFrameCount = 0
        while filled < frameCount {
            let chunk = min(frameCount - filled, scratch.frameCapacity)
            scratch.frameLength = 0
            do {
                try file.read(into: scratch, frameCount: chunk)
            } catch {
                throw AudioFilePlaybackError.engineSetupFailed(description: error.localizedDescription)
            }
            let readCount = scratch.frameLength
            if readCount == 0 {
                break
            }
            let copyCount = Int(min(readCount, frameCount - filled))
            for channel in 0..<channelCount {
                outputChannels[channel]
                    .advanced(by: Int(filled))
                    .update(from: scratchChannels[channel], count: copyCount)
            }
            filled += AVAudioFrameCount(copyCount)
        }

        guard filled > 0 else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "empty loop segment")
        }
        output.frameLength = filled
        return output
    }

    private func finishPlaybackLocked(metadata: AudioFileMetadata, events: inout [AudioFilePlaybackEvent]) {
        playbackGeneration &+= 1
        activeLoopFrames = nil
        longLoopContext = nil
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
