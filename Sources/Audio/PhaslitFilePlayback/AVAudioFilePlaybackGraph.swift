import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLocalization

/// Offline rendering configuration that runs the full `AVAudioEngine` graph without audio hardware.
package struct ManualRenderingConfiguration: Equatable, Sendable {
    package var sampleRate: Double
    package var maximumFrameCount: AVAudioFrameCount

    package init(sampleRate: Double = 48_000, maximumFrameCount: AVAudioFrameCount = 4_096) {
        self.sampleRate = sampleRate
        self.maximumFrameCount = maximumFrameCount
    }
}

/// Planar stereo samples produced by `AVAudioFilePlaybackBackend.renderOffline(frames:)`.
struct AudioFileOfflineRenderResult {
    var left: [Float]
    var right: [Float]
    var sampleRate: Double
}

/// Owns an assembled `AVAudioEngine` node graph for local audio file playback.
///
/// Graph: `AVAudioPlayerNode` → `AVAudioMixerNode` → `SpatialIsolationAudioUnit` →
/// `AVAudioUnitTimePitch` → main mixer → output.
///
/// Placing `AVAudioUnitTimePitch` downstream of `SpatialIsolationAudioUnit` preserves the original
/// stereo L/R phase coherence for spatial covariance estimation during pitch transposition and matches
/// the live-capture processing order.
struct AVAudioFilePlaybackGraph {
    /// Applies a resolved Core Audio output `AudioDeviceID` to an `AVAudioOutputNode`.
    typealias OutputDeviceApplier = @Sendable (AVAudioOutputNode, AudioDeviceID) throws -> Void

    let engine: AVAudioEngine
    let player: AVAudioPlayerNode
    let timePitch: AVAudioUnitTimePitch
    let effect: AVAudioUnitEffect
    let dspConfiguration: DSPConfiguration
    let outputDeviceID: AudioDeviceID?
    let resetHandle: PipelineResetHandle
    let processingFormat: AVAudioFormat
    let configurationObserver: (any NSObjectProtocol)?

    static func shouldBypassTimePitch(rate: Float, isTransposeEnabled: Bool) -> Bool {
        AudioFilePlaybackSpeed.isDefault(rate) && !isTransposeEnabled
    }

    /// Applies `deviceID` to `outputNode.audioUnit` using the public `kAudioOutputUnitProperty_CurrentDevice` API.
    static func applyOutputDevice(_ deviceID: AudioDeviceID, to outputNode: AVAudioOutputNode) throws {
        guard let audioUnit = outputNode.audioUnit else {
            throw AudioFilePlaybackError.engineSetupFailed(
                description: "AVAudioOutputNode audioUnit is unavailable"
            )
        }
        var mutableDeviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw AudioFilePlaybackError.engineSetupFailed(
                description: "Failed to set output device \(deviceID) (OSStatus \(status))"
            )
        }
    }

    static func build(
        for file: AVAudioFile,
        playbackRate: Float,
        pitchTranspose: PitchTranspose,
        isPitchTransposeEnabled: Bool,
        dspConfiguration: DSPConfiguration,
        manualRendering: ManualRenderingConfiguration?,
        outputDeviceID: AudioDeviceID? = nil,
        applyOutputDevice: Bool? = nil,
        observeConfigurationChanges: Bool? = nil,
        outputDeviceApplier: @escaping OutputDeviceApplier = { outputNode, deviceID in
            try AVAudioFilePlaybackGraph.applyOutputDevice(deviceID, to: outputNode)
        },
        spectralProcessorFactory: @escaping @Sendable (DSPConfiguration, Double) -> (any StereoSpectralProcessor)?,
        onConfigurationChange: @escaping @Sendable (ObjectIdentifier) -> Void
    ) throws -> AVAudioFilePlaybackGraph {
        let engine = AVAudioEngine()
        var observer: (any NSObjectProtocol)?
        var completed = false
        defer {
            if !completed {
                if let observer {
                    NotificationCenter.default.removeObserver(observer)
                }
                engine.stop()
                engine.reset()
            }
        }

        let shouldApplyOutputDevice = applyOutputDevice ?? (manualRendering == nil)
        if shouldApplyOutputDevice, let outputDeviceID {
            do {
                try outputDeviceApplier(engine.outputNode, outputDeviceID)
            } catch {
                throw AudioFilePlaybackError.wrap(error)
            }
        }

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
        timePitch.rate = playbackRate
        timePitch.pitch = isPitchTransposeEnabled ? pitchTranspose.cents : 0
        timePitch.bypass = shouldBypassTimePitch(rate: playbackRate, isTransposeEnabled: isPitchTransposeEnabled)

        let (effect, resetHandle) = SpatialIsolationAudioUnit.makeEffectNode(
            dspConfiguration: dspConfiguration,
            spectralProcessorFactory: { sampleRate in
                spectralProcessorFactory(dspConfiguration, sampleRate)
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
        engine.connect(mixer, to: effect, format: processingFormat)
        engine.connect(effect, to: timePitch, format: processingFormat)
        engine.connect(timePitch, to: engine.mainMixerNode, format: processingFormat)
        if manualRendering != nil {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: processingFormat)
        }

        let shouldObserveConfigurationChanges = observeConfigurationChanges ?? (manualRendering == nil)
        if shouldObserveConfigurationChanges {
            let engineID = ObjectIdentifier(engine)
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                onConfigurationChange(engineID)
            }
        }

        completed = true
        return AVAudioFilePlaybackGraph(
            engine: engine,
            player: player,
            timePitch: timePitch,
            effect: effect,
            dspConfiguration: dspConfiguration,
            outputDeviceID: shouldApplyOutputDevice ? outputDeviceID : nil,
            resetHandle: resetHandle,
            processingFormat: processingFormat,
            configurationObserver: observer
        )
    }

    func startEngine() throws {
        guard !engine.isRunning else {
            return
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            throw AudioFilePlaybackError.playbackStartFailed(description: error.localizedDescription)
        }
    }

    func applyTimePitch(
        rate: Float,
        transpose: PitchTranspose,
        isTransposeEnabled: Bool,
        isPlaying: Bool,
        triggerDeclickIfPlaying: Bool
    ) {
        let shouldBypass = Self.shouldBypassTimePitch(rate: rate, isTransposeEnabled: isTransposeEnabled)
        let bypassChanged = timePitch.bypass != shouldBypass
        timePitch.rate = rate
        timePitch.pitch = isTransposeEnabled ? transpose.cents : 0
        timePitch.bypass = shouldBypass
        if triggerDeclickIfPlaying, isPlaying, bypassChanged {
            resetHandle.requestDeclick()
        }
    }

    func renderOffline(
        frames: Int,
        maximumFrameCount: AVAudioFrameCount
    ) throws -> AudioFileOfflineRenderResult {
        let format = processingFormat
        let chunkCapacity = AVAudioFrameCount(maximumFrameCount)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            throw AudioFilePlaybackError.engineSetupFailed(description: "render buffer allocation failed")
        }

        var result = AudioFileOfflineRenderResult(left: [], right: [], sampleRate: format.sampleRate)
        result.left.reserveCapacity(frames)
        result.right.reserveCapacity(frames)
        var remaining = frames
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, Int(chunkCapacity)))
            let status = try engine.renderOffline(count, to: chunk)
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

    func dismantle() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        player.stop()
        engine.stop()
        engine.reset()
    }
}

/// Validates and opens local audio files for `AVAudioFilePlaybackBackend`.
enum AudioFileValidator {
    struct LoadedFile {
        let file: AVAudioFile
        let metadata: AudioFileMetadata
    }

    static func openAudioFile(at url: URL) throws -> LoadedFile {
        let fileName = url.lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw AudioFilePlaybackError.fileNotFound(fileName: fileName)
        }
        guard !isDirectory.boolValue else {
            throw AudioFilePlaybackError.unsupportedFormat(
                fileName: fileName,
                reason: PhaslitL10n.string("error.filePlayback.reason.isDirectory")
            )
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
                reason: PhaslitL10n.string("error.filePlayback.reason.unreadableAudio")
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
                reason: PhaslitL10n.format(
                    "error.filePlayback.reason.unknownChannelLayout",
                    Int(format.channelCount)
                )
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
