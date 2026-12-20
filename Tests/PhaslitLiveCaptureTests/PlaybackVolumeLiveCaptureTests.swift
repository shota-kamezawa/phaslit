import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

@Suite("PlaybackVolume Live Capture Tests")
struct PlaybackVolumeLiveCaptureTests {
    @Test("routeWithPipeline applies gain accuracy (1.0 / 0.5 / 0.0) and mute silence accurately")
    func gainAccuracyAndMuteSilence() throws {
        let sampleRate = 48_000.0
        let totalFrames = 12_288
        let blockSize = 512
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        func runWithVolume(_ volume: PlaybackVolumeParameters) throws -> [Float] {
            let pipeline = try StereoSTFTPipeline(
                configuration: .standard,
                sampleRate: sampleRate
            )
            let scratch = StereoRenderScratch(capacity: 4_096)
            var smoother = PlaybackGainSmoother(initialGain: volume.effectiveGain, sampleRate: sampleRate)
            var output: [Float] = []
            output.reserveCapacity(totalFrames * 2)

            for start in stride(from: 0, to: totalFrames, by: blockSize) {
                let count = min(blockSize, totalFrames - start)
                var input = [Float](repeating: 0, count: count * 2)
                for frame in 0..<count {
                    let t = Double(start + frame) / sampleRate
                    input[frame * 2] = Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
                    input[frame * 2 + 1] = Float(0.3 * sin(2.0 * Double.pi * 880.0 * t))
                }
                let outInit = [Float](repeating: 0, count: count * 2)
                withVolumeTestAudioBufferList(buffers: [(2, input)]) { inList in
                    withVolumeTestMutableAudioBufferList(buffers: [(2, outInit)]) { outList, extract in
                        withUnsafeMutablePointer(to: &smoother) { smootherPtr in
                            _ = AudioBufferRouter.routeWithPipeline(
                                input: inList,
                                output: outList,
                                layout: layout,
                                pipeline: pipeline,
                                scratch: scratch,
                                playbackVolume: volume,
                                playbackGainSmoother: smootherPtr
                            )
                        }
                        output.append(contentsOf: extract()[0])
                    }
                }
            }
            return output
        }

        let unity = try runWithVolume(PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let half = try runWithVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let zero = try runWithVolume(PlaybackVolumeParameters(gain: 0.0, isMuted: false))
        let muted = try runWithVolume(PlaybackVolumeParameters(gain: 0.8, isMuted: true))

        let steadyStart = 4_096 * 2
        let steadyEnd = totalFrames * 2
        var maxHalfError: Float = 0
        var maxZeroSample: Float = 0
        var maxMutedSample: Float = 0

        for index in steadyStart..<steadyEnd {
            maxHalfError = max(maxHalfError, abs(half[index] - unity[index] * 0.5))
            maxZeroSample = max(maxZeroSample, abs(zero[index]))
            maxMutedSample = max(maxMutedSample, abs(muted[index]))
        }

        #expect(maxHalfError < 1e-4)
        #expect(maxZeroSample == 0.0)
        #expect(maxMutedSample == 0.0)
    }

    @Test("routeWithPipeline suppresses click discontinuities on abrupt volume and mute transitions")
    func abruptVolumeAndMuteChangesSuppressClicks() throws {
        let sampleRate = 48_000.0
        let blockSize = 512
        let frequencyHz = 100.0
        let amplitude: Float = 0.6
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        let pipeline = try StereoSTFTPipeline(configuration: .standard, sampleRate: sampleRate)
        let scratch = StereoRenderScratch(capacity: 4_096)
        var smoother = PlaybackGainSmoother(initialGain: 1.0, sampleRate: sampleRate)
        var sampleCursor = 0

        func renderBlocks(count blocks: Int, volume: PlaybackVolumeParameters) -> [Float] {
            var left: [Float] = []
            left.reserveCapacity(blocks * blockSize)
            for _ in 0..<blocks {
                var input = [Float](repeating: 0, count: blockSize * 2)
                for frame in 0..<blockSize {
                    let t = Double(sampleCursor + frame) / sampleRate
                    let sample = amplitude * Float(sin(2.0 * Double.pi * frequencyHz * t))
                    input[frame * 2] = sample
                    input[frame * 2 + 1] = sample
                }
                sampleCursor += blockSize

                let outInit = [Float](repeating: 0, count: blockSize * 2)
                withVolumeTestAudioBufferList(buffers: [(2, input)]) { inList in
                    withVolumeTestMutableAudioBufferList(buffers: [(2, outInit)]) { outList, extract in
                        withUnsafeMutablePointer(to: &smoother) { smootherPtr in
                            _ = AudioBufferRouter.routeWithPipeline(
                                input: inList,
                                output: outList,
                                layout: layout,
                                pipeline: pipeline,
                                scratch: scratch,
                                playbackVolume: volume,
                                playbackGainSmoother: smootherPtr
                            )
                        }
                        let interleaved = extract()[0]
                        for frame in 0..<blockSize {
                            left.append(interleaved[frame * 2])
                        }
                    }
                }
            }
            return left
        }

        let warmup = renderBlocks(count: 8, volume: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        var lastSample = warmup.last ?? 0

        let muteRamp = renderBlocks(count: 8, volume: PlaybackVolumeParameters(gain: 1.0, isMuted: true))
        let unmuteRamp = renderBlocks(count: 8, volume: PlaybackVolumeParameters(gain: 1.0, isMuted: false))

        var maxStep: Float = 0
        for sample in muteRamp + unmuteRamp {
            maxStep = max(maxStep, abs(sample - lastSample))
            lastSample = sample
        }

        // Unsmoothed step at peak would be ~0.6; smoothed 5 ms ramp keeps sample-to-sample step well under 0.03.
        #expect(maxStep < 0.03)
        let mutedTailPeak = muteRamp.suffix(1_024).reduce(Float(0)) { max($0, abs($1)) }
        let unmutedTailPeak = unmuteRamp.suffix(1_024).reduce(Float(0)) { max($0, abs($1)) }
        #expect(mutedTailPeak < 1e-4)
        #expect(unmutedTailPeak > 0.5)
    }

    @Test("Playback volume remains effective during SpatialParameters.bypass and keeps 2D spectrum pre-fader")
    func spatialBypassAndPreFaderSpectrumInvariance() throws {
        let sampleRate = 48_000.0
        let blockSize = 512
        let blocks = 16
        let layout = PassthroughLayout(
            inputBufferOffset: 0,
            inputBufferCount: 1,
            inputIsNonInterleaved: false,
            inputChannelsPerFrame: 2,
            outputIsNonInterleaved: false,
            outputChannelsPerFrame: 2
        )

        func runSession(
            bypass: Bool,
            volume: PlaybackVolumeParameters
        ) throws -> (tailPeakLeft: Float, tailPeakRight: Float, spectrum: SpatialSpectrumSnapshot) {
            let parameterStore = SpatialParameterStore(
                initial: SpatialParameters(pan: -1.0, width: 0.15, mode: .isolate, depth: 1.0, bypass: bypass)
            )
            let spectrumBuffer = SpatialSpectrumBuffer()
            let analyzer = SpatialSpectrumAnalyzer(
                fftSize: DSPConfiguration.standard.fftSize,
                sampleRate: sampleRate,
                buffer: spectrumBuffer
            )
            let processor = SpatialIsolationProcessor(
                parameterStore: parameterStore,
                smoothingFactor: 1.0,
                spectrumAnalyzer: analyzer,
                fftSize: DSPConfiguration.standard.fftSize
            )
            let pipeline = try StereoSTFTPipeline(
                configuration: .standard,
                sampleRate: sampleRate,
                spectralProcessor: processor
            )
            let scratch = StereoRenderScratch(capacity: 4_096)
            var smoother = PlaybackGainSmoother(initialGain: volume.effectiveGain, sampleRate: sampleRate)

            var outLeft: [Float] = []
            var outRight: [Float] = []
            outLeft.reserveCapacity(blocks * blockSize)
            outRight.reserveCapacity(blocks * blockSize)

            for blockIndex in 0..<blocks {
                var input = [Float](repeating: 0, count: blockSize * 2)
                for frame in 0..<blockSize {
                    let t = Double(blockIndex * blockSize + frame) / sampleRate
                    input[frame * 2] = Float(0.4 * sin(2.0 * Double.pi * 468.75 * t))
                    input[frame * 2 + 1] = Float(0.4 * sin(2.0 * Double.pi * 937.5 * t))
                }
                let outInit = [Float](repeating: 0, count: blockSize * 2)
                withVolumeTestAudioBufferList(buffers: [(2, input)]) { inList in
                    withVolumeTestMutableAudioBufferList(buffers: [(2, outInit)]) { outList, extract in
                        withUnsafeMutablePointer(to: &smoother) { smootherPtr in
                            _ = AudioBufferRouter.routeWithPipeline(
                                input: inList,
                                output: outList,
                                layout: layout,
                                pipeline: pipeline,
                                scratch: scratch,
                                playbackVolume: volume,
                                playbackGainSmoother: smootherPtr
                            )
                        }
                        let routed = extract()[0]
                        for frame in 0..<blockSize {
                            outLeft.append(routed[frame * 2])
                            outRight.append(routed[frame * 2 + 1])
                        }
                    }
                }
            }

            let tailStart = outLeft.count / 2
            let peakL = outLeft[tailStart...].reduce(Float(0)) { max($0, abs($1)) }
            let peakR = outRight[tailStart...].reduce(Float(0)) { max($0, abs($1)) }
            let frame = spectrumBuffer.latestSnapshot()
            return (peakL, peakR, frame)
        }

        // Spatial bypass ON: playback volume still scales and mutes both channels.
        let bypassFull = try runSession(bypass: true, volume: PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        let bypassHalf = try runSession(bypass: true, volume: PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let bypassMuted = try runSession(bypass: true, volume: PlaybackVolumeParameters(gain: 0.8, isMuted: true))

        #expect(bypassFull.tailPeakLeft > 0.35)
        #expect(bypassFull.tailPeakRight > 0.35)
        #expect(abs(bypassHalf.tailPeakLeft / bypassFull.tailPeakLeft - 0.5) < 0.02)
        #expect(abs(bypassHalf.tailPeakRight / bypassFull.tailPeakRight - 0.5) < 0.02)
        #expect(bypassMuted.tailPeakLeft == 0.0)
        #expect(bypassMuted.tailPeakRight == 0.0)

        // Pre-fader 2D spectrum analysis must be completely invariant to playback volume & mute.
        #expect(bypassFull.spectrum.peakNormalizedLevel > 0.1)
        #expect(abs(bypassFull.spectrum.peakNormalizedLevel - bypassHalf.spectrum.peakNormalizedLevel) < 1e-5)
        #expect(abs(bypassFull.spectrum.peakNormalizedLevel - bypassMuted.spectrum.peakNormalizedLevel) < 1e-5)
        for index in 0..<bypassFull.spectrum.cells.count {
            #expect(abs(bypassFull.spectrum.cells[index] - bypassMuted.spectrum.cells[index]) < 1e-5)
        }
    }

    @Test("CoreAudioPassthroughBackend IOProc preserves volume and mute across session reconfiguration without leakage")
    func backendIOProcPreservesVolumeAndMuteAcrossReconfiguration() throws {
        let state = MockVolumeHALState()
        let volumeStore = PlaybackVolumeStore(initial: PlaybackVolumeParameters(gain: 0.5, isMuted: false))
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(fftSize: 256, hopSize: 64),
            playbackVolumeStore: volumeStore,
            hal: state.hal
        )
        let engine = ProcessTapAudioEngine(backend: backend)
        #expect(engine.playbackVolume == PlaybackVolumeParameters(gain: 0.5, isMuted: false))

        func runIOProc(
            proc: AudioDeviceIOProc,
            clientData: UnsafeMutableRawPointer,
            blocks: Int
        ) -> [Float] {
            var now = AudioTimeStamp()
            var inTime = AudioTimeStamp()
            var outTime = AudioTimeStamp()
            let blockFrames = 256
            var result: [Float] = []
            result.reserveCapacity(blocks * blockFrames * 2)

            for block in 0..<blocks {
                var tap = [Float](repeating: 0, count: blockFrames * 2)
                for frame in 0..<blockFrames {
                    let t = Double(block * blockFrames + frame) / 48_000.0
                    let sample = Float(0.4 * sin(2.0 * Double.pi * 440.0 * t))
                    tap[frame * 2] = sample
                    tap[frame * 2 + 1] = sample
                }
                let outInit = [Float](repeating: 0, count: blockFrames * 2)
                withVolumeTestAudioBufferList(buffers: [(2, tap)]) { inList in
                    withVolumeTestMutableAudioBufferList(buffers: [(2, outInit)]) { outList, extract in
                        _ = proc(300, &now, inList, &inTime, outList, &outTime, clientData)
                        result.append(contentsOf: extract()[0])
                    }
                }
            }
            return result
        }

        // Session 1: starts at 0.5 gain -> steady-state peak must be ~0.2 (0.4 * 0.5).
        _ = try engine.start(source: .systemAudio)
        let proc1 = try #require(state.capturedIOProc)
        let data1 = try #require(state.capturedClientData)
        let session1Out = runIOProc(proc: proc1, clientData: data1, blocks: 8)
        let session1Peak = session1Out.suffix(1_024).reduce(Float(0)) { max($0, abs($1)) }
        #expect(abs(session1Peak - 0.2) < 0.02)

        // Mute via engine API and simulate session restart / reconfiguration:
        // Session 2 must initialize its smoother directly at 0.0 so zero audio leaks even on the first blocks.
        engine.setPlaybackVolume(PlaybackVolumeParameters(gain: 0.5, isMuted: true))
        #expect(volumeStore.load() == PlaybackVolumeParameters(gain: 0.5, isMuted: true))

        _ = try engine.start(source: .systemAudio)
        let proc2 = try #require(state.capturedIOProc)
        let data2 = try #require(state.capturedClientData)
        let session2Out = runIOProc(proc: proc2, clientData: data2, blocks: 8)
        let session2Max = session2Out.reduce(Float(0)) { max($0, abs($1)) }
        #expect(session2Max == 0.0)

        engine.stop()
    }
}

// MARK: - Minimal Mock HAL & Buffer Helpers

private final class MockVolumeHALState: @unchecked Sendable {
    var capturedIOProc: AudioDeviceIOProc?
    var capturedClientData: UnsafeMutableRawPointer?

    private static let stereoFloat32 = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    var hal: CoreAudioPassthroughHAL {
        CoreAudioPassthroughHAL(
            defaultOutputDevice: {
                AudioOutputDevice(id: 100, uid: "MockOut", name: "Mock Output", sampleRate: 48_000)
            },
            isDeviceAlive: { _ in true },
            streamConfigurationChannelCounts: { deviceID, scope in
                if deviceID == 100 && scope == kAudioDevicePropertyScopeInput {
                    return []
                }
                return [2]
            },
            translatePIDToProcessObject: { _ in 900 },
            processObjectList: { [900] },
            processPID: { _ in ProcessInfo.processInfo.processIdentifier },
            createProcessTap: { _ in (noErr, 200) },
            destroyProcessTap: { _ in noErr },
            tapUID: { _ in "mock-tap" },
            tapFormat: { _ in Self.stereoFloat32 },
            createAggregateDevice: { _ in (noErr, 300) },
            destroyAggregateDevice: { _ in noErr },
            streamIDs: { _, scope in scope == kAudioDevicePropertyScopeOutput ? [401] : [402] },
            streamVirtualFormat: { _ in Self.stereoFloat32 },
            deviceStreamFormat: { _, _ in Self.stereoFloat32 },
            deviceLatencyInfo: { _, rate in
                CoreAudioDeviceLatencyInfo(
                    sampleRate: rate,
                    bufferFrameSize: 256,
                    outputDeviceLatency: 64,
                    outputSafetyOffset: 32,
                    outputStreamLatency: 16
                )
            },
            createIOProcID: { _, ioProc, clientData in
                self.capturedIOProc = ioProc
                self.capturedClientData = clientData
                return (noErr, ioProc)
            },
            destroyIOProcID: { _, _ in noErr },
            startDevice: { _, _ in noErr },
            stopDevice: { _, _ in noErr }
        )
    }
}

private func withVolumeTestAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafePointer<AudioBufferList>) -> Void
) {
    withVolumeTestMutableAudioBufferList(buffers: buffers) { mutablePointer, _ in
        body(UnsafePointer(mutablePointer))
    }
}

private func withVolumeTestMutableAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafeMutablePointer<AudioBufferList>, () -> [[Float]]) -> Void
) {
    let bufferCount = buffers.count
    let byteSize =
        MemoryLayout<AudioBufferList>.size + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.stride
    let rawList = UnsafeMutableRawPointer.allocate(
        byteCount: byteSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawList.deallocate() }

    var allocated: [(UnsafeMutablePointer<Float>, Int)] = []
    defer {
        for (ptr, _) in allocated {
            ptr.deallocate()
        }
    }

    let listPointer = rawList.assumingMemoryBound(to: AudioBufferList.self)
    listPointer.pointee.mNumberBuffers = UInt32(bufferCount)
    let audioBuffers = UnsafeMutableAudioBufferListPointer(listPointer)
    for (index, item) in buffers.enumerated() {
        let ptr = UnsafeMutablePointer<Float>.allocate(capacity: max(1, item.samples.count))
        for (i, sample) in item.samples.enumerated() {
            ptr[i] = sample
        }
        allocated.append((ptr, item.samples.count))
        audioBuffers[index] = AudioBuffer(
            mNumberChannels: item.channels,
            mDataByteSize: UInt32(item.samples.count * MemoryLayout<Float>.size),
            mData: ptr
        )
    }

    body(listPointer) {
        allocated.map { ptr, count in
            Array(UnsafeBufferPointer(start: ptr, count: count))
        }
    }
}
