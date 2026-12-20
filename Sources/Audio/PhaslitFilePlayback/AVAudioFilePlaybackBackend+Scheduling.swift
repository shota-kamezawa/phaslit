import AVFAudio
import Foundation

extension AVAudioFilePlaybackBackend {
    // MARK: - Playback & A-B Loop Scheduling

    func startPlaybackLocked(file: AVAudioFile, from frame: AVAudioFramePosition) throws {
        let graph = try ensureGraphLocked(for: file)
        graph.applyTimePitch(
            rate: currentPlaybackRate,
            transpose: currentPitchTranspose,
            isTransposeEnabled: isCurrentPitchTransposeEnabled,
            isPlaying: currentState.isPlaying,
            triggerDeclickIfPlaying: false
        )
        try graph.startEngine()
        graph.player.stop()
        try schedulePlaybackLocked(graph: graph, file: file, from: frame)
        graph.player.play()
    }

    private func schedulePlaybackLocked(
        graph: AVAudioFilePlaybackGraph,
        file: AVAudioFile,
        from frame: AVAudioFramePosition
    ) throws {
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
        graph: AVAudioFilePlaybackGraph,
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
        graph: AVAudioFilePlaybackGraph,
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

    // MARK: - Completion & Configuration Change

    func finishPlaybackLocked(metadata: AudioFileMetadata, events: inout [AudioFilePlaybackEvent]) {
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

    func handleConfigurationChange(engineID: ObjectIdentifier) {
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
}
