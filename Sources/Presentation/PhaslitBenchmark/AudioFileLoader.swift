import AVFAudio
import Foundation

/// Decoded planar Float32 stereo audio segment loaded from a local file for read-only analysis.
struct LoadedStereoAudio: Sendable {
    let filePath: String
    let fileName: String
    let formatLabel: String
    let sampleRate: Double
    let sourceChannelCount: Int
    let totalDurationSeconds: Double
    let sectionStartSeconds: Double
    let sectionEndSeconds: Double
    let left: [Float]
    let right: [Float]

    var frameCount: Int {
        min(left.count, right.count)
    }

    var analyzedDurationSeconds: Double {
        guard sampleRate > 0.0 else {
            return 0.0
        }
        return Double(frameCount) / sampleRate
    }
}

/// Errors thrown while opening or decoding a local audio file via `AVAudioFile`.
enum AudioLoadError: Error, Equatable, LocalizedError, Sendable {
    case fileNotFound(String)
    case openFailed(path: String, reason: String)
    case invalidFormat(String)
    case emptyAudio(String)
    case sectionOutOfRange(startSeconds: Double, durationSeconds: Double)
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Audio file not found: \(path)"
        case .openFailed(let path, let reason):
            return "Failed to open audio file (\(path)): \(reason)"
        case .invalidFormat(let detail):
            return "Invalid audio format: \(detail)"
        case .emptyAudio(let path):
            return "Audio file contains no frames: \(path)"
        case .sectionOutOfRange(let startSeconds, let durationSeconds):
            let startText = String(format: "%.2f", startSeconds)
            let durationText = String(format: "%.2f", durationSeconds)
            return "--section start time (\(startText)s) is outside audio duration (\(durationText)s)."
        case .readFailed(let reason):
            return "Failed to read audio data: \(reason)"
        }
    }
}

/// Read-only local audio file loader backed by public `AVFAudio` (`AVAudioFile`).
enum AudioFileLoader {
    private static let readChunkFrames: AVAudioFrameCount = 65_536

    /// Loads a local audio file into planar Float32 stereo buffers (mono is duplicated to L/R).
    static func load(path: String, section: SectionRange? = nil) throws -> LoadedStereoAudio {
        let expandedPath = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath).standardizedFileURL

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AudioLoadError.fileNotFound(url.path)
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioLoadError.openFailed(path: url.path, reason: error.localizedDescription)
        }

        let processingFormat = audioFile.processingFormat
        let sampleRate = processingFormat.sampleRate
        let channelCount = Int(processingFormat.channelCount)
        let totalFrames = Int(audioFile.length)

        guard sampleRate.isFinite, sampleRate > 0.0 else {
            throw AudioLoadError.invalidFormat("sampleRate=\(sampleRate)")
        }
        guard channelCount >= 1 else {
            throw AudioLoadError.invalidFormat("channelCount=\(channelCount)")
        }
        guard totalFrames > 0 else {
            throw AudioLoadError.emptyAudio(url.path)
        }

        let totalDuration = Double(totalFrames) / sampleRate
        let startFrame: Int
        let requestedFrameCount: Int

        if let section {
            let computedStart = Int((section.startSeconds * sampleRate).rounded(.down))
            guard computedStart >= 0, computedStart < totalFrames else {
                throw AudioLoadError.sectionOutOfRange(
                    startSeconds: section.startSeconds,
                    durationSeconds: totalDuration
                )
            }
            let computedEnd: Int
            if let endSeconds = section.endSeconds {
                computedEnd = min(totalFrames, Int((endSeconds * sampleRate).rounded(.up)))
            } else {
                computedEnd = totalFrames
            }
            guard computedEnd > computedStart else {
                throw AudioLoadError.sectionOutOfRange(
                    startSeconds: section.startSeconds,
                    durationSeconds: totalDuration
                )
            }
            startFrame = computedStart
            requestedFrameCount = computedEnd - computedStart
        } else {
            startFrame = 0
            requestedFrameCount = totalFrames
        }

        if startFrame > 0 {
            audioFile.framePosition = AVAudioFramePosition(startFrame)
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: readChunkFrames) else {
            throw AudioLoadError.readFailed("Failed to allocate PCM buffer.")
        }

        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(requestedFrameCount)
        right.reserveCapacity(requestedFrameCount)

        var remaining = requestedFrameCount
        while remaining > 0 {
            let framesToRead = AVAudioFrameCount(min(remaining, Int(readChunkFrames)))
            buffer.frameLength = 0
            do {
                try audioFile.read(into: buffer, frameCount: framesToRead)
            } catch {
                throw AudioLoadError.readFailed(error.localizedDescription)
            }

            let framesRead = Int(buffer.frameLength)
            if framesRead == 0 {
                break
            }

            guard let channelData = buffer.floatChannelData else {
                throw AudioLoadError.readFailed("Failed to access Float32 channel data.")
            }

            let leftSource = UnsafeBufferPointer(start: channelData[0], count: framesRead)
            left.append(contentsOf: leftSource)
            if channelCount >= 2 {
                let rightSource = UnsafeBufferPointer(start: channelData[1], count: framesRead)
                right.append(contentsOf: rightSource)
            } else {
                right.append(contentsOf: leftSource)
            }

            remaining -= framesRead
        }

        guard !left.isEmpty else {
            throw AudioLoadError.emptyAudio(url.path)
        }

        let actualFrameCount = min(left.count, right.count)
        let formatExt = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let formatLabel = formatExt.isEmpty ? "AUDIO" : formatExt
        let sectionStart = Double(startFrame) / sampleRate
        let sectionEnd = Double(startFrame + actualFrameCount) / sampleRate

        return LoadedStereoAudio(
            filePath: url.path,
            fileName: url.lastPathComponent,
            formatLabel: formatLabel,
            sampleRate: sampleRate,
            sourceChannelCount: channelCount,
            totalDurationSeconds: totalDuration,
            sectionStartSeconds: sectionStart,
            sectionEndSeconds: sectionEnd,
            left: left,
            right: right
        )
    }
}
