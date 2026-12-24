import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorModels and Atomics Tests")
struct InputMonitorModelsAndAtomicsTests {
    // MARK: - InputMonitorChannelRouting

    @Test("availableOptions generates expected mono and stereo choices for 0, 1, 2, 3, and 4 channels")
    func channelRoutingAvailableOptions() {
        #expect(InputMonitorChannelRouting.availableOptions(forInputChannelCount: 0).isEmpty)
        #expect(InputMonitorChannelRouting.availableOptions(forInputChannelCount: -2).isEmpty)

        #expect(
            InputMonitorChannelRouting.availableOptions(forInputChannelCount: 1) == [
                .mono(channelIndex: 0)
            ]
        )

        #expect(
            InputMonitorChannelRouting.availableOptions(forInputChannelCount: 2) == [
                .mono(channelIndex: 0),
                .mono(channelIndex: 1),
                .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
            ]
        )

        #expect(
            InputMonitorChannelRouting.availableOptions(forInputChannelCount: 3) == [
                .mono(channelIndex: 0),
                .mono(channelIndex: 1),
                .mono(channelIndex: 2),
                .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
            ]
        )

        #expect(
            InputMonitorChannelRouting.availableOptions(forInputChannelCount: 4) == [
                .mono(channelIndex: 0),
                .mono(channelIndex: 1),
                .mono(channelIndex: 2),
                .mono(channelIndex: 3),
                .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
                .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
            ]
        )
    }

    @Test("resolved safely falls back when channel routing exceeds input device channels")
    func channelRoutingFallbackResolution() {
        // 1-channel device always falls back to Ch 1 Mono.
        #expect(InputMonitorChannelRouting.ch1Mono.resolved(forInputChannelCount: 1) == .ch1Mono)
        #expect(InputMonitorChannelRouting.ch2Mono.resolved(forInputChannelCount: 1) == .ch1Mono)
        #expect(InputMonitorChannelRouting.ch1And2Stereo.resolved(forInputChannelCount: 1) == .ch1Mono)
        #expect(InputMonitorChannelRouting.mono(channelIndex: -1).resolved(forInputChannelCount: 1) == .ch1Mono)
        #expect(InputMonitorChannelRouting.ch1And2Stereo.resolved(forInputChannelCount: 0) == .ch1Mono)

        // 2-channel device preserves valid choices and falls back out-of-range choices safely.
        #expect(InputMonitorChannelRouting.ch2Mono.resolved(forInputChannelCount: 2) == .ch2Mono)
        #expect(InputMonitorChannelRouting.ch1And2Stereo.resolved(forInputChannelCount: 2) == .ch1And2Stereo)
        #expect(InputMonitorChannelRouting.mono(channelIndex: 3).resolved(forInputChannelCount: 2) == .ch1Mono)
        #expect(InputMonitorChannelRouting.mono(channelIndex: -2).resolved(forInputChannelCount: 2) == .ch1Mono)
        #expect(
            InputMonitorChannelRouting.stereo(leftChannelIndex: 2, rightChannelIndex: 3)
                .resolved(forInputChannelCount: 2) == .ch1And2Stereo
        )
        #expect(
            InputMonitorChannelRouting.stereo(leftChannelIndex: -1, rightChannelIndex: 1)
                .resolved(forInputChannelCount: 2) == .ch1And2Stereo
        )

        // 4-channel device preserves Ch 3-4 stereo and Ch 4 mono.
        let ch34 = InputMonitorChannelRouting.stereo(leftChannelIndex: 2, rightChannelIndex: 3)
        #expect(ch34.isValid(forInputChannelCount: 4))
        #expect(!ch34.isValid(forInputChannelCount: 2))
        #expect(!ch34.isValid(forInputChannelCount: 0))
        #expect(ch34.resolved(forInputChannelCount: 4) == ch34)

        // Display names and identifiers are 1-based and distinct.
        #expect(InputMonitorChannelRouting.ch1Mono.displayName == "Ch 1 (Mono → 両耳)")
        #expect(InputMonitorChannelRouting.ch2Mono.displayName == "Ch 2 (Mono → 両耳)")
        #expect(InputMonitorChannelRouting.ch1And2Stereo.displayName == "Ch 1-2 (Stereo)")
        #expect(InputMonitorChannelRouting.ch1Mono.isMono)
        #expect(!InputMonitorChannelRouting.ch1Mono.isStereo)
        #expect(InputMonitorChannelRouting.ch1And2Stereo.isStereo)
        #expect(!InputMonitorChannelRouting.ch1And2Stereo.isMono)
        #expect(InputMonitorChannelRouting.ch1Mono.id != InputMonitorChannelRouting.ch2Mono.id)
        #expect(InputMonitorChannelRouting.ch1Mono.id != InputMonitorChannelRouting.ch1And2Stereo.id)
    }

    @Test("InputMonitorChannelRouting Codable round-trips and sanitizes corrupted payloads")
    func channelRoutingCodable() throws {
        let cases: [InputMonitorChannelRouting] = [
            .mono(channelIndex: 0),
            .mono(channelIndex: 3),
            .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
            .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
        ]
        for original in cases {
            let encoded = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: encoded)
            #expect(decoded == original)
        }

        let corruptedKind = Data(#"{"kind":"surround","channelIndex":5}"#.utf8)
        let fallback = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: corruptedKind)
        #expect(fallback == .default)

        let negativeMono = Data(#"{"kind":"mono","channelIndex":-4}"#.utf8)
        let clampedMono = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: negativeMono)
        #expect(clampedMono == .mono(channelIndex: 0))

        let negativeStereo = Data(#"{"kind":"stereo","leftChannelIndex":-2,"rightChannelIndex":-1}"#.utf8)
        let clampedStereo = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: negativeStereo)
        #expect(clampedStereo == .stereo(leftChannelIndex: 0, rightChannelIndex: 0))
    }

    // MARK: - InputMonitorBufferSize

    @Test("InputMonitorBufferSize exposes 64/128/256/512 presets with duration and clamping helpers")
    func bufferSizePresetsAndHelpers() throws {
        #expect(InputMonitorBufferSize.allCases.map(\.rawValue) == [64, 128, 256, 512])
        #expect(InputMonitorBufferSize.default == .frames128)
        #expect(InputMonitorBufferSize.frames128.frameCount == 128)
        #expect(InputMonitorBufferSize.frames128.id == 128)
        #expect(InputMonitorBufferSize.frames256.displayName == "256 samples")

        let duration = InputMonitorBufferSize.frames128.durationSeconds(atSampleRate: 48_000.0)
        #expect(abs(duration - (128.0 / 48_000.0)) < 1e-9)
        #expect(InputMonitorBufferSize.frames128.durationSeconds(atSampleRate: 0) == 0)
        #expect(InputMonitorBufferSize.frames128.durationSeconds(atSampleRate: .nan) == 0)

        #expect(InputMonitorBufferSize.frames64.clampedFrameSize(within: 128...512) == 128)
        #expect(InputMonitorBufferSize.frames256.clampedFrameSize(within: 128...512) == 256)
        #expect(InputMonitorBufferSize.frames512.clampedFrameSize(within: 64...256) == 256)

        #expect(InputMonitorBufferSize.nearest(to: 32) == .frames64)
        #expect(InputMonitorBufferSize.nearest(to: 96) == .frames64)
        #expect(InputMonitorBufferSize.nearest(to: 120) == .frames128)
        #expect(InputMonitorBufferSize.nearest(to: 200) == .frames256)
        #expect(InputMonitorBufferSize.nearest(to: 1024) == .frames512)

        let encoded = try JSONEncoder().encode(InputMonitorBufferSize.frames256)
        let decoded = try JSONDecoder().decode(InputMonitorBufferSize.self, from: encoded)
        #expect(decoded == .frames256)
    }

    // MARK: - InputMonitorParameters & InputMonitorLevelSnapshot

    @Test("InputMonitorParameters sanitizes gain and handles mute and Codable payloads")
    func monitorParametersSanitizationAndCodable() throws {
        var params = InputMonitorParameters(gain: 5.0, channelRouting: .ch1And2Stereo, isMuted: false)
        #expect(params.gain == InputMonitorParameters.gainRange.upperBound)
        #expect(params.effectiveGain == InputMonitorParameters.gainRange.upperBound)

        params.gain = -1.0
        #expect(params.gain == 0.0)

        params.gain = .nan
        #expect(params.gain == InputMonitorParameters.defaultGain)

        params.gain = 0.75
        params.isMuted = true
        #expect(params.effectiveGain == 0.0)

        let data = try JSONEncoder().encode(params)
        let decoded = try JSONDecoder().decode(InputMonitorParameters.self, from: data)
        #expect(decoded == params)

        let corruptJSON = Data(#"{"gain":"invalid","isMuted":"yes"}"#.utf8)
        let recovered = try JSONDecoder().decode(InputMonitorParameters.self, from: corruptJSON)
        #expect(recovered == InputMonitorParameters())
    }

    @Test("InputMonitorLevelSnapshot computes combined peak, RMS, and dBFS accurately")
    func levelSnapshotMetricsAndDecibels() {
        let silent = InputMonitorLevelSnapshot.silent
        #expect(silent.peak == 0)
        #expect(silent.rms == 0)
        #expect(!silent.isClipping)
        #expect(silent.peakDecibels == InputMonitorLevelSnapshot.defaultFloorDecibels)
        #expect(silent.rmsDecibels == InputMonitorLevelSnapshot.defaultFloorDecibels)

        let snapshot = InputMonitorLevelSnapshot(
            leftPeak: 1.0,
            rightPeak: 0.5,
            leftRMS: 0.6,
            rightRMS: 0.8,
            isClipping: true,
            frameCount: 256
        )
        #expect(snapshot.peak == 1.0)
        // sqrt(0.5 * (0.36 + 0.64)) = sqrt(0.5) ≈ 0.70710678
        #expect(abs(snapshot.rms - sqrt(0.5)) < 1e-5)
        #expect(abs(snapshot.peakDecibels - 0.0) < 1e-4)
        #expect(abs(snapshot.leftPeakDecibels - 0.0) < 1e-4)
        #expect(abs(snapshot.rightPeakDecibels - (-6.0206)) < 1e-2)
        #expect(snapshot.isClipping)
        #expect(snapshot.frameCount == 256)

        // Sanitizes negative / non-finite levels cleanly.
        let sanitized = InputMonitorLevelSnapshot(
            leftPeak: .nan,
            rightPeak: -0.5,
            leftRMS: .infinity,
            rightRMS: -.infinity,
            isClipping: false,
            frameCount: -10
        )
        #expect(sanitized == .silent)
        #expect(InputMonitorLevelSnapshot.linearToDecibels(.nan) == InputMonitorLevelSnapshot.defaultFloorDecibels)
        #expect(InputMonitorLevelSnapshot.linearToDecibels(-1.0) == InputMonitorLevelSnapshot.defaultFloorDecibels)
    }

    // MARK: - CPhaslitAtomics Lock-Free Bridges

    @Test("InputMonitorControlStore round-trips all fields via both wrapper and raw pointer API")
    func controlStoreRoundTrip() {
        let initial = InputMonitorParameters(gain: 0.5, channelRouting: .ch1Mono, isMuted: false)
        let store = InputMonitorControlStore(initial: initial)

        #expect(store.load() == initial)
        #expect(store.tryLoadRealtime() == initial)
        #expect(InputMonitorControlStore.tryLoadRealtime(from: store.pointer) == initial)

        let next = InputMonitorParameters(
            gain: 1.5,
            channelRouting: .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
            isMuted: true
        )
        store.store(next)
        #expect(store.load() == next)
        #expect(store.tryLoadRealtime() == next)

        let updated = store.update { params in
            params.gain = 0.8
            params.channelRouting = .ch2Mono
            params.isMuted = false
        }
        #expect(updated == InputMonitorParameters(gain: 0.8, channelRouting: .ch2Mono, isMuted: false))
        #expect(store.tryLoadRealtime() == updated)
    }

    @Test("InputMonitorControlStore never produces torn snapshots under concurrent reads and writes")
    func controlStoreConcurrentAccessNeverTears() async {
        let profileA = InputMonitorParameters(
            gain: 0.25,
            channelRouting: .mono(channelIndex: 1),
            isMuted: false
        )
        let profileB = InputMonitorParameters(
            gain: 1.75,
            channelRouting: .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
            isMuted: true
        )

        let store = InputMonitorControlStore(initial: profileA)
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

    @Test("InputMonitorLevelBox round-trips snapshots and never tears under concurrent access")
    func levelBoxRoundTripAndConcurrency() async {
        let box = InputMonitorLevelBox()
        #expect(box.tryLoad() == .silent)

        let snapA = InputMonitorLevelSnapshot(
            leftPeak: 0.5,
            rightPeak: 0.25,
            leftRMS: 0.35,
            rightRMS: 0.175,
            isClipping: false,
            frameCount: 128
        )
        let snapB = InputMonitorLevelSnapshot(
            leftPeak: 1.05,
            rightPeak: 0.9,
            leftRMS: 0.72,
            rightRMS: 0.64,
            isClipping: true,
            frameCount: 256
        )

        InputMonitorLevelBox.storeRealtime(snapA, into: box.pointer)
        #expect(box.tryLoad() == snapA)

        box.reset()
        #expect(box.tryLoad() == .silent)

        let iterations = 40_000
        let writer = Task.detached(priority: .high) {
            for index in 0..<iterations {
                box.store(index.isMultiple(of: 2) ? snapA : snapB)
            }
            box.store(snapB)
        }

        let reader = Task.detached(priority: .userInitiated) { () -> (reads: Int, tornCount: Int) in
            var reads = 0
            var tornCount = 0
            for _ in 0..<(iterations * 2) {
                if let loaded = box.tryLoad(maxAttempts: 1) {
                    reads += 1
                    if loaded != snapA && loaded != snapB && loaded != .silent {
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
        #expect(box.tryLoad() == snapB)
    }

    @Test("CoreAudioHAL preset buffer size overload forwards to HAL and fails gracefully for unknown devices")
    func coreAudioHALPresetBufferSizeOverload() {
        let invalidID = AudioDeviceID(kAudioObjectUnknown)
        do {
            _ = try CoreAudioHAL.setBufferFrameSize(.frames128, for: invalidID)
            Issue.record("Expected AudioCaptureError.devicePropertyUnavailable for kAudioObjectUnknown")
        } catch let AudioCaptureError.devicePropertyUnavailable(property, status) {
            #expect(property == "kAudioDevicePropertyBufferFrameSize")
            #expect(status != noErr)
        } catch {
            Issue.record("Unexpected error for kAudioObjectUnknown: \(error)")
        }
    }
}
