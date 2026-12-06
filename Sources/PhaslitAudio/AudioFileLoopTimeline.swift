import AVFAudio
import Foundation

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
