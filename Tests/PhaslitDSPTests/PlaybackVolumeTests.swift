import Foundation
import Testing

@testable import PhaslitDSP

@Suite("PlaybackVolume Tests")
struct PlaybackVolumeTests {
    @Test("Default parameters are unity gain and unmuted")
    func defaultParameters() {
        let params = PlaybackVolumeParameters()
        #expect(params.gain == 1.0)
        #expect(!params.isMuted)
        #expect(params.effectiveGain == 1.0)
    }

    @Test("Out-of-range and non-finite gains are safely sanitized without boost above unity")
    func sanitizesOutOfRangeAndNonFiniteGains() {
        let negative = PlaybackVolumeParameters(gain: -0.5)
        #expect(negative.gain == 0.0)
        #expect(negative.effectiveGain == 0.0)

        let overUnity = PlaybackVolumeParameters(gain: 2.5)
        #expect(overUnity.gain == 1.0)
        #expect(overUnity.effectiveGain == 1.0)

        let nan = PlaybackVolumeParameters(gain: .nan)
        #expect(nan.gain == PlaybackVolumeParameters.defaultGain)

        let posInf = PlaybackVolumeParameters(gain: .infinity)
        #expect(posInf.gain == PlaybackVolumeParameters.defaultGain)

        let negInf = PlaybackVolumeParameters(gain: -.infinity)
        #expect(negInf.gain == PlaybackVolumeParameters.defaultGain)

        var mutated = PlaybackVolumeParameters(gain: 0.5, isMuted: false)
        mutated.gain = 1.5
        #expect(mutated.gain == 1.0)
        mutated.gain = -1.0
        #expect(mutated.gain == 0.0)
        mutated.gain = .nan
        #expect(mutated.gain == 1.0)
    }

    @Test("Effective gain returns 0 when muted while preserving configured gain")
    func effectiveGainRespectsMute() {
        var params = PlaybackVolumeParameters(gain: 0.65, isMuted: false)
        #expect(abs(params.effectiveGain - 0.65) < 1e-6)

        params.isMuted = true
        #expect(params.gain == 0.65)
        #expect(params.effectiveGain == 0.0)

        params.isMuted = false
        #expect(abs(params.effectiveGain - 0.65) < 1e-6)
    }

    @Test("Codable round-trip and corrupted payload sanitization")
    func codableRoundTripAndSanitization() throws {
        let original = PlaybackVolumeParameters(gain: 0.42, isMuted: true)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PlaybackVolumeParameters.self, from: encoded)
        #expect(decoded == original)

        let clampedJSON = Data(#"{"gain": 3.5, "isMuted": false}"#.utf8)
        let clamped = try JSONDecoder().decode(PlaybackVolumeParameters.self, from: clampedJSON)
        #expect(clamped.gain == 1.0)
        #expect(!clamped.isMuted)

        let missingJSON = Data("{}".utf8)
        let fallback = try JSONDecoder().decode(PlaybackVolumeParameters.self, from: missingJSON)
        #expect(fallback == PlaybackVolumeParameters())

        let corruptJSON = Data(#"{"gain": "bad", "isMuted": 123}"#.utf8)
        let recovered = try JSONDecoder().decode(PlaybackVolumeParameters.self, from: corruptJSON)
        #expect(recovered == PlaybackVolumeParameters())
    }

    @Test("PlaybackVolumeStore round-trips values lock-free via tryLoadRealtime")
    func storeRoundTrip() {
        let store = PlaybackVolumeStore()
        #expect(store.load() == PlaybackVolumeParameters(gain: 1.0, isMuted: false))
        #expect(store.tryLoadRealtime() == PlaybackVolumeParameters(gain: 1.0, isMuted: false))

        let samples: [PlaybackVolumeParameters] = [
            PlaybackVolumeParameters(gain: 0.0, isMuted: false),
            PlaybackVolumeParameters(gain: 0.5, isMuted: false),
            PlaybackVolumeParameters(gain: 0.5, isMuted: true),
            PlaybackVolumeParameters(gain: 1.0, isMuted: true),
            PlaybackVolumeParameters(gain: 0.75, isMuted: false),
        ]

        for sample in samples {
            store.store(sample)
            #expect(store.load() == sample)
            #expect(store.tryLoadRealtime() == sample)
            #expect(PlaybackVolumeStore.tryLoadRealtime(from: UnsafePointer(store.pointer)) == sample)
        }

        let updated = store.update { params in
            params.gain = 0.25
            params.isMuted = true
        }
        #expect(updated == PlaybackVolumeParameters(gain: 0.25, isMuted: true))
        #expect(store.tryLoadRealtime() == updated)
    }

    @Test("Concurrent writer and wait-free realtime reader never observe torn playback volume snapshots")
    func concurrentAccessNeverTearsSnapshots() async {
        let profileA = PlaybackVolumeParameters(gain: 0.25, isMuted: false)
        let profileB = PlaybackVolumeParameters(gain: 0.85, isMuted: true)
        let store = PlaybackVolumeStore(initial: profileA)
        let iterations = 40_000

        let writer = Task.detached(priority: .userInitiated) {
            for index in 0..<iterations {
                store.store(index.isMultiple(of: 2) ? profileA : profileB)
            }
            store.store(profileB)
        }

        let reader = Task.detached(priority: .high) { () -> (reads: Int, tornCount: Int) in
            var reads = 0
            var tornCount = 0
            for _ in 0..<(iterations * 2) {
                if let snapshot = store.tryLoadRealtime() {
                    reads += 1
                    if snapshot != profileA && snapshot != profileB {
                        tornCount += 1
                    }
                }
            }
            return (reads, tornCount)
        }

        await writer.value
        let result = await reader.value

        #expect(result.reads > 0)
        #expect(result.tornCount == 0)
        #expect(store.tryLoadRealtime() == profileB)
    }

    @Test("PlaybackGainSmoother converges smoothly to 0.0 / 0.5 / 1.0 and prevents step clicks")
    func smootherConvergenceAndClickSuppression() {
        let sampleRate = 48_000.0
        let alpha = PlaybackGainSmoother.coefficient(
            sampleRate: sampleRate,
            timeConstantSeconds: PlaybackGainSmoother.defaultTimeConstantSeconds
        )
        #expect(alpha > 0.0 && alpha < 0.01)
        #expect(PlaybackGainSmoother.coefficient(sampleRate: 0, timeConstantSeconds: 0.005) == 1.0)
        #expect(PlaybackGainSmoother.coefficient(sampleRate: sampleRate, timeConstantSeconds: -1) == 1.0)

        var smoother = PlaybackGainSmoother(initialGain: 1.0, sampleRate: sampleRate)
        var previous = smoother.currentGain
        var maxStep: Float = 0

        // Ramp from 1.0 -> 0.0 over 50 ms (2400 samples)
        for _ in 0..<2_400 {
            let next = smoother.nextGain(target: 0.0)
            #expect(next <= previous + 1e-7)
            maxStep = max(maxStep, abs(next - previous))
            previous = next
        }
        #expect(maxStep < 0.01)
        #expect(smoother.currentGain < 1e-4)

        // Ramp from 0.0 -> 0.5 over 50 ms
        smoother.reset(to: 0.0)
        previous = 0.0
        maxStep = 0
        for _ in 0..<2_400 {
            let next = smoother.nextGain(target: 0.5)
            #expect(next >= previous - 1e-7)
            maxStep = max(maxStep, abs(next - previous))
            previous = next
        }
        #expect(maxStep < 0.005)
        #expect(abs(smoother.currentGain - 0.5) < 1e-4)

        // Ramp from 0.5 -> 1.0 over 50 ms
        for _ in 0..<2_400 {
            _ = smoother.nextGain(target: 1.0)
        }
        #expect(abs(smoother.currentGain - 1.0) < 1e-4)
    }

    @Test("PlaybackGainSmoother applyPlanar and applyInterleavedStereo scale and mute accurately")
    func smootherApplyPlanarAndInterleaved() {
        let frameCount = 256
        var left = [Float](repeating: 0.8, count: frameCount)
        var right = [Float](repeating: -0.4, count: frameCount)

        // Steady-state 1.0 leaves buffers untouched.
        var unitySmoother = PlaybackGainSmoother(initialGain: 1.0, sampleRate: 48_000)
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                unitySmoother.applyPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: frameCount,
                    targetGain: 1.0
                )
            }
        }
        #expect(left.allSatisfy { $0 == 0.8 })
        #expect(right.allSatisfy { $0 == -0.4 })

        // Zero frame count is a safe no-op for both planar and interleaved paths.
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                unitySmoother.applyPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 0,
                    targetGain: 0.0
                )
            }
        }
        #expect(left.allSatisfy { $0 == 0.8 })
        #expect(right.allSatisfy { $0 == -0.4 })

        // Steady-state 0.5 halves amplitude accurately.
        var halfSmoother = PlaybackGainSmoother(initialGain: 0.5, sampleRate: 48_000)
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                halfSmoother.applyPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: frameCount,
                    targetGain: 0.5
                )
            }
        }
        #expect(left.allSatisfy { abs($0 - 0.4) < 1e-6 })
        #expect(right.allSatisfy { abs($0 + 0.2) < 1e-6 })

        // Steady-state 0.0 zeroes buffers completely.
        var muteSmoother = PlaybackGainSmoother(initialGain: 0.0, sampleRate: 48_000)
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                muteSmoother.applyPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: frameCount,
                    targetGain: 0.0
                )
            }
        }
        #expect(left.allSatisfy { $0 == 0.0 })
        #expect(right.allSatisfy { $0 == 0.0 })

        // Ramping planar path (1.0 -> 0.0 over 2,400 samples) tapers smoothly without clicks.
        let rampFrames = 2_400
        var rampLeft = [Float](repeating: 1.0, count: rampFrames)
        var rampRight = [Float](repeating: -1.0, count: rampFrames)
        var rampPlanarSmoother = PlaybackGainSmoother(initialGain: 1.0, sampleRate: 48_000)
        rampLeft.withUnsafeMutableBufferPointer { lBuf in
            rampRight.withUnsafeMutableBufferPointer { rBuf in
                rampPlanarSmoother.applyPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: rampFrames,
                    targetGain: 0.0
                )
            }
        }
        #expect(rampLeft[0] > 0.99)
        #expect(abs(rampLeft[rampFrames - 1]) < 1e-4)
        #expect(abs(rampRight[rampFrames - 1]) < 1e-4)
        var maxPlanarStep: Float = 0
        for index in 1..<rampFrames {
            maxPlanarStep = max(maxPlanarStep, abs(rampLeft[index] - rampLeft[index - 1]))
        }
        #expect(maxPlanarStep < 0.01)

        // Interleaved stereo zero frame count and steady-state 1.0 leave buffers untouched.
        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            interleaved[frame * 2] = 0.6
            interleaved[frame * 2 + 1] = -0.2
        }
        var interleavedUnity = PlaybackGainSmoother(initialGain: 1.0, sampleRate: 48_000)
        interleaved.withUnsafeMutableBufferPointer { buf in
            interleavedUnity.applyInterleavedStereo(
                samples: buf.baseAddress!,
                frameCount: 0,
                targetGain: 0.0
            )
            interleavedUnity.applyInterleavedStereo(
                samples: buf.baseAddress!,
                frameCount: frameCount,
                targetGain: 1.0
            )
        }
        for frame in 0..<frameCount {
            #expect(interleaved[frame * 2] == 0.6)
            #expect(interleaved[frame * 2 + 1] == -0.2)
        }

        // Interleaved stereo steady-state 0.5 and 0.0.
        var interleavedSmoother = PlaybackGainSmoother(initialGain: 0.5, sampleRate: 48_000)
        interleaved.withUnsafeMutableBufferPointer { buf in
            interleavedSmoother.applyInterleavedStereo(
                samples: buf.baseAddress!,
                frameCount: frameCount,
                targetGain: 0.5
            )
        }
        for frame in 0..<frameCount {
            #expect(abs(interleaved[frame * 2] - 0.3) < 1e-6)
            #expect(abs(interleaved[frame * 2 + 1] + 0.1) < 1e-6)
        }

        var interleavedMute = PlaybackGainSmoother(initialGain: 0.0, sampleRate: 48_000)
        interleaved.withUnsafeMutableBufferPointer { buf in
            interleavedMute.applyInterleavedStereo(
                samples: buf.baseAddress!,
                frameCount: frameCount,
                targetGain: 0.0
            )
        }
        #expect(interleaved.allSatisfy { $0 == 0.0 })

        // Ramping interleaved path (1.0 -> 0.0 over 2,400 samples) tapers smoothly without clicks.
        var rampInterleaved = [Float](repeating: 0, count: rampFrames * 2)
        for frame in 0..<rampFrames {
            rampInterleaved[frame * 2] = 1.0
            rampInterleaved[frame * 2 + 1] = -1.0
        }
        var rampInterleavedSmoother = PlaybackGainSmoother(initialGain: 1.0, sampleRate: 48_000)
        rampInterleaved.withUnsafeMutableBufferPointer { buf in
            rampInterleavedSmoother.applyInterleavedStereo(
                samples: buf.baseAddress!,
                frameCount: rampFrames,
                targetGain: 0.0
            )
        }
        #expect(rampInterleaved[0] > 0.99)
        #expect(abs(rampInterleaved[(rampFrames - 1) * 2]) < 1e-4)
        #expect(abs(rampInterleaved[(rampFrames - 1) * 2 + 1]) < 1e-4)
        var maxInterleavedStep: Float = 0
        for frame in 1..<rampFrames {
            maxInterleavedStep = max(
                maxInterleavedStep,
                abs(rampInterleaved[frame * 2] - rampInterleaved[(frame - 1) * 2])
            )
        }
        #expect(maxInterleavedStep < 0.01)
    }
}
