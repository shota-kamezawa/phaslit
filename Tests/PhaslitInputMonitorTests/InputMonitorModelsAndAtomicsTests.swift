import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitLocalization
import Testing

@testable import PhaslitInputMonitor

@Suite("InputMonitorModels and Atomics Tests")
struct InputMonitorModelsAndAtomicsTests {
    // MARK: - InputMonitorChannelRouting

    struct AvailableOptionsCase: Sendable, CustomTestStringConvertible {
        let label: String
        let channelCount: Int
        let expected: [InputMonitorChannelRouting]

        var testDescription: String { label }
    }

    @Test(
        "availableOptions generates expected mono and stereo choices for 0, 1, 2, 3, and 4 channels",
        arguments: [
            AvailableOptionsCase(label: "0 channels -> empty", channelCount: 0, expected: []),
            AvailableOptionsCase(label: "-2 channels -> empty", channelCount: -2, expected: []),
            AvailableOptionsCase(label: "1 channel -> Ch 1 Mono", channelCount: 1, expected: [.mono(channelIndex: 0)]),
            AvailableOptionsCase(
                label: "2 channels -> Ch 1/2 Mono + Ch 1-2 Stereo",
                channelCount: 2,
                expected: [
                    .mono(channelIndex: 0), .mono(channelIndex: 1), .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
                ]
            ),
            AvailableOptionsCase(
                label: "3 channels -> Ch 1/2/3 Mono + Ch 1-2 Stereo",
                channelCount: 3,
                expected: [
                    .mono(channelIndex: 0),
                    .mono(channelIndex: 1),
                    .mono(channelIndex: 2),
                    .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
                ]
            ),
            AvailableOptionsCase(
                label: "4 channels -> Ch 1..4 Mono + Ch 1-2/3-4 Stereo",
                channelCount: 4,
                expected: [
                    .mono(channelIndex: 0),
                    .mono(channelIndex: 1),
                    .mono(channelIndex: 2),
                    .mono(channelIndex: 3),
                    .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
                    .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
                ]
            ),
        ]
    )
    func channelRoutingAvailableOptions(testCase: AvailableOptionsCase) {
        // When
        let actual = InputMonitorChannelRouting.availableOptions(forInputChannelCount: testCase.channelCount)

        // Then
        #expect(actual == testCase.expected)
    }

    struct RoutingFallbackCase: Sendable, CustomTestStringConvertible {
        let label: String
        let routing: InputMonitorChannelRouting
        let channelCount: Int
        let expected: InputMonitorChannelRouting

        var testDescription: String { label }
    }

    @Test(
        "resolved safely falls back when channel routing exceeds input device channels",
        arguments: [
            // 1-channel and 0-channel devices always fall back to Ch 1 Mono.
            RoutingFallbackCase(
                label: "1ch: ch1Mono preserved", routing: .ch1Mono, channelCount: 1, expected: .ch1Mono),
            RoutingFallbackCase(
                label: "1ch: ch2Mono -> ch1Mono", routing: .ch2Mono, channelCount: 1, expected: .ch1Mono),
            RoutingFallbackCase(
                label: "1ch: ch1And2Stereo -> ch1Mono", routing: .ch1And2Stereo, channelCount: 1, expected: .ch1Mono),
            RoutingFallbackCase(
                label: "1ch: negative mono -> ch1Mono", routing: .mono(channelIndex: -1), channelCount: 1,
                expected: .ch1Mono),
            RoutingFallbackCase(
                label: "0ch: ch1And2Stereo -> ch1Mono", routing: .ch1And2Stereo, channelCount: 0, expected: .ch1Mono),
            // 2-channel device preserves valid choices and falls back out-of-range choices safely.
            RoutingFallbackCase(
                label: "2ch: ch2Mono preserved", routing: .ch2Mono, channelCount: 2, expected: .ch2Mono),
            RoutingFallbackCase(
                label: "2ch: ch1And2Stereo preserved", routing: .ch1And2Stereo, channelCount: 2,
                expected: .ch1And2Stereo),
            RoutingFallbackCase(
                label: "2ch: mono(3) -> ch1Mono", routing: .mono(channelIndex: 3), channelCount: 2, expected: .ch1Mono),
            RoutingFallbackCase(
                label: "2ch: mono(-2) -> ch1Mono", routing: .mono(channelIndex: -2), channelCount: 2, expected: .ch1Mono
            ),
            RoutingFallbackCase(
                label: "2ch: stereo(2,3) -> ch1And2Stereo",
                routing: .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
                channelCount: 2,
                expected: .ch1And2Stereo
            ),
            RoutingFallbackCase(
                label: "2ch: stereo(-1,1) -> ch1And2Stereo",
                routing: .stereo(leftChannelIndex: -1, rightChannelIndex: 1),
                channelCount: 2,
                expected: .ch1And2Stereo
            ),
            // 4-channel device preserves Ch 3-4 stereo.
            RoutingFallbackCase(
                label: "4ch: stereo(2,3) preserved",
                routing: .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
                channelCount: 4,
                expected: .stereo(leftChannelIndex: 2, rightChannelIndex: 3)
            ),
        ]
    )
    func channelRoutingFallbackResolution(testCase: RoutingFallbackCase) {
        // When
        let resolved = testCase.routing.resolved(forInputChannelCount: testCase.channelCount)

        // Then
        #expect(resolved == testCase.expected)
    }

    @Test("InputMonitorChannelRouting exposes validity, 1-based display names, and distinct IDs")
    func channelRoutingMetadataAndValidity() {
        let ch34 = InputMonitorChannelRouting.stereo(leftChannelIndex: 2, rightChannelIndex: 3)
        #expect(ch34.isValid(forInputChannelCount: 4))
        #expect(!ch34.isValid(forInputChannelCount: 2))
        #expect(!ch34.isValid(forInputChannelCount: 0))

        // Display names and identifiers are 1-based and distinct across supported languages.
        PhaslitL10n.withLanguage(.en) {
            #expect(InputMonitorChannelRouting.ch1Mono.displayName == "Ch 1 (Mono → Both Ears)")
            #expect(InputMonitorChannelRouting.ch2Mono.displayName == "Ch 2 (Mono → Both Ears)")
            #expect(InputMonitorChannelRouting.ch1And2Stereo.displayName == "Ch 1-2 (Stereo)")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(InputMonitorChannelRouting.ch1Mono.displayName == "Ch 1 (Mono → 両耳)")
            #expect(InputMonitorChannelRouting.ch2Mono.displayName == "Ch 2 (Mono → 両耳)")
            #expect(InputMonitorChannelRouting.ch1And2Stereo.displayName == "Ch 1-2 (Stereo)")
        }
        #expect(InputMonitorChannelRouting.ch1Mono.isMono)
        #expect(!InputMonitorChannelRouting.ch1Mono.isStereo)
        #expect(InputMonitorChannelRouting.ch1And2Stereo.isStereo)
        #expect(!InputMonitorChannelRouting.ch1And2Stereo.isMono)
        #expect(InputMonitorChannelRouting.ch1Mono.id != InputMonitorChannelRouting.ch2Mono.id)
        #expect(InputMonitorChannelRouting.ch1Mono.id != InputMonitorChannelRouting.ch1And2Stereo.id)
    }

    @Test(
        "InputMonitorChannelRouting Codable round-trips valid routings accurately",
        arguments: [
            InputMonitorChannelRouting.mono(channelIndex: 0),
            .mono(channelIndex: 3),
            .stereo(leftChannelIndex: 0, rightChannelIndex: 1),
            .stereo(leftChannelIndex: 2, rightChannelIndex: 3),
        ]
    )
    func channelRoutingCodableRoundTrip(original: InputMonitorChannelRouting) throws {
        // When
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: encoded)

        // Then
        #expect(decoded == original)
    }

    struct CorruptedRoutingJSONCase: Sendable, CustomTestStringConvertible {
        let label: String
        let json: String
        let expected: InputMonitorChannelRouting

        var testDescription: String { label }
    }

    @Test(
        "InputMonitorChannelRouting Codable sanitizes corrupted and negative payloads",
        arguments: [
            CorruptedRoutingJSONCase(
                label: "unknown kind -> default",
                json: #"{"kind":"surround","channelIndex":5}"#,
                expected: .default
            ),
            CorruptedRoutingJSONCase(
                label: "negative mono index -> 0",
                json: #"{"kind":"mono","channelIndex":-4}"#,
                expected: .mono(channelIndex: 0)
            ),
            CorruptedRoutingJSONCase(
                label: "negative stereo indices -> (0, 0)",
                json: #"{"kind":"stereo","leftChannelIndex":-2,"rightChannelIndex":-1}"#,
                expected: .stereo(leftChannelIndex: 0, rightChannelIndex: 0)
            ),
        ]
    )
    func channelRoutingCodableSanitization(testCase: CorruptedRoutingJSONCase) throws {
        // When
        let decoded = try JSONDecoder().decode(InputMonitorChannelRouting.self, from: Data(testCase.json.utf8))

        // Then
        #expect(decoded == testCase.expected)
    }

    // MARK: - InputMonitorBufferSize

    struct BufferSizeClampCase: Sendable, CustomTestStringConvertible {
        let label: String
        let size: InputMonitorBufferSize
        let range: ClosedRange<UInt32>
        let expected: UInt32

        var testDescription: String { label }
    }

    @Test(
        "InputMonitorBufferSize clamps preset frame sizes within hardware range",
        arguments: [
            BufferSizeClampCase(label: "64 within 128...512 -> 128", size: .frames64, range: 128...512, expected: 128),
            BufferSizeClampCase(
                label: "256 within 128...512 -> 256", size: .frames256, range: 128...512, expected: 256),
            BufferSizeClampCase(label: "512 within 64...256 -> 256", size: .frames512, range: 64...256, expected: 256),
        ]
    )
    func bufferSizeClampsWithinHardwareRange(testCase: BufferSizeClampCase) {
        // When
        let actual = testCase.size.clampedFrameSize(within: testCase.range)

        // Then
        #expect(actual == testCase.expected)
    }

    struct NearestBufferSizeCase: Sendable, CustomTestStringConvertible {
        let label: String
        let frameSize: UInt32
        let expected: InputMonitorBufferSize

        var testDescription: String { label }
    }

    @Test(
        "InputMonitorBufferSize.nearest selects the closest preset for arbitrary frame counts",
        arguments: [
            NearestBufferSizeCase(label: "32 -> frames64", frameSize: 32, expected: .frames64),
            NearestBufferSizeCase(label: "96 -> frames64", frameSize: 96, expected: .frames64),
            NearestBufferSizeCase(label: "120 -> frames128", frameSize: 120, expected: .frames128),
            NearestBufferSizeCase(label: "200 -> frames256", frameSize: 200, expected: .frames256),
            NearestBufferSizeCase(label: "1024 -> frames512", frameSize: 1024, expected: .frames512),
        ]
    )
    func bufferSizeNearestSelection(testCase: NearestBufferSizeCase) {
        // When
        let actual = InputMonitorBufferSize.nearest(to: testCase.frameSize)

        // Then
        #expect(actual == testCase.expected)
    }

    @Test("InputMonitorBufferSize exposes 64/128/256/512 presets with duration and Codable support")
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
