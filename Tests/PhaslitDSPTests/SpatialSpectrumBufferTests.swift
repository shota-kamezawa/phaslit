import Dispatch
import Foundation
import Testing

@testable import PhaslitDSP

@Suite("SpatialSpectrumBuffer Tests")
struct SpatialSpectrumBufferTests {
    @Test("Grid configuration validates bounds and performs round-trip coordinate conversions")
    func gridConfigurationMappings() {
        let config = SpatialSpectrumGridConfiguration()
        #expect(config.isValid)
        #expect(config.panColumns == 41)
        #expect(config.frequencyBands == 32)
        #expect(config.cellCount == 41 * 32)
        #expect(abs(config.pan(forColumn: 20)) < 1e-6)
        #expect(abs(config.pan(forColumn: 0) - (-1.0)) < 1e-6)
        #expect(abs(config.pan(forColumn: 40) - 1.0) < 1e-6)

        // Logarithmic frequency <-> normalized Y round-trip.
        let testFrequencies: [Float] = [20.0, 63.0, 200.0, 1_000.0, 5_000.0, 20_000.0]
        for freq in testFrequencies {
            let y = config.normalizedY(forFrequencyHz: freq)
            let roundTripped = config.frequencyHz(forNormalizedY: y)
            #expect(abs(roundTripped - freq) / freq < 1e-4)
        }

        // 632.45 Hz is geometric midpoint of 20..20_000 Hz -> y ~= 0.5.
        let geometricMid = sqrt(20.0 * 20_000.0)
        #expect(abs(config.normalizedY(forFrequencyHz: Float(geometricMid)) - 0.5) < 1e-4)

        // Endpoints and non-finite guards.
        #expect(config.normalizedY(forFrequencyHz: 1.0) == 0.0)
        #expect(config.normalizedY(forFrequencyHz: 40_000.0) == 1.0)
        #expect(config.normalizedY(forFrequencyHz: .nan) == 0.0)
        #expect(config.frequencyHz(forNormalizedY: -1.0) == config.minFrequencyHz)
        #expect(config.frequencyHz(forNormalizedY: 2.0) == config.maxFrequencyHz)
        #expect(config.frequencyHz(forNormalizedY: .nan) == config.minFrequencyHz)

        // Pan <-> normalized X round-trip & guards.
        for pan: Float in [-1.0, -0.5, 0.0, 0.5, 1.0] {
            let x = config.normalizedX(forPan: pan)
            #expect(abs(config.pan(forNormalizedX: x) - pan) < 1e-6)
        }
        #expect(config.normalizedX(forPan: .nan) == 0.5)
        #expect(config.pan(forNormalizedX: .infinity) == 0.0)

        // Band frequency bounds are strictly monotonic and contiguous.
        var previousHigh = config.minFrequencyHz
        for band in 0..<config.frequencyBands {
            let bounds = config.bandFrequencyBounds(for: band)
            #expect(abs(bounds.lowHz - previousHigh) / previousHigh < 1e-4)
            #expect(bounds.lowHz < bounds.centerHz)
            #expect(bounds.centerHz < bounds.highHz)
            #expect(config.bandIndex(forFrequencyHz: bounds.centerHz) == band)
            previousHigh = bounds.highHz
        }
        #expect(abs(previousHigh - config.maxFrequencyHz) / config.maxFrequencyHz < 1e-4)
        #expect(config.bandIndex(forFrequencyHz: 10.0) == nil)
        #expect(config.bandIndex(forFrequencyHz: 25_000.0) == nil)
        #expect(config.bandIndex(forFrequencyHz: config.maxFrequencyHz) == config.frequencyBands - 1)

        // Invalid configuration detection & sanitized fallback.
        let invalid = SpatialSpectrumGridConfiguration(
            panColumns: 1,
            frequencyBands: 1,
            minFrequencyHz: 1_000.0,
            maxFrequencyHz: 500.0
        )
        #expect(!invalid.isValid)
        #expect(invalid.cellCount == 0)
        #expect(invalid.sanitized == SpatialSpectrumGridConfiguration())
    }

    @Test("Decibel magnitude normalization maps floor, ceiling, and midpoint accurately")
    func decibelNormalization() {
        let config = SpatialSpectrumGridConfiguration(minDecibels: -72.0, maxDecibels: -6.0)
        #expect(config.normalizedMagnitude(forPower: 0.0) == 0.0)
        #expect(config.normalizedMagnitude(forPower: -1.0) == 0.0)
        #expect(config.normalizedMagnitude(forPower: .nan) == 0.0)

        let floorPower = pow(10.0, -72.0 / 10.0) as Float
        let ceilPower = pow(10.0, -6.0 / 10.0) as Float
        let midPower = pow(10.0, -39.0 / 10.0) as Float

        #expect(config.normalizedMagnitude(forPower: floorPower * 0.5) == 0.0)
        #expect(abs(config.normalizedMagnitude(forPower: midPower) - 0.5) < 1e-4)
        #expect(config.normalizedMagnitude(forPower: ceilPower) == 1.0)
        #expect(config.normalizedMagnitude(forPower: 1.0) == 1.0)
    }

    @Test("Triple buffer round-trips latest snapshot, tracks dirty state, and toggles active flag")
    func tripleBufferLifecycle() {
        let config = SpatialSpectrumGridConfiguration(panColumns: 5, frequencyBands: 4)
        let buffer = SpatialSpectrumBuffer(configuration: config)

        #expect(buffer.isConsumerActive)
        buffer.setConsumerActive(false)
        #expect(!buffer.isConsumerActive)
        buffer.setConsumerActive(true)
        #expect(buffer.isConsumerActive)

        var snapshot = SpatialSpectrumSnapshot.silent(configuration: config)
        #expect(snapshot.isSilent)
        // Nothing published yet.
        #expect(!buffer.readLatest(into: &snapshot))

        // Write two consecutive frames without reading; consumer must receive the latest frame.
        buffer.writeRealtime { cells in
            for i in cells.indices {
                cells[i] = 0.25
            }
            return (sampleRate: 44_100.0, peakNormalizedLevel: 0.25)
        }
        buffer.writeRealtime { cells in
            for i in cells.indices {
                cells[i] = 0.85
            }
            return (sampleRate: 96_000.0, peakNormalizedLevel: 0.85)
        }

        let didRead = buffer.readLatest(into: &snapshot)
        #expect(didRead)
        #expect(snapshot.frameSequence == 2)
        #expect(snapshot.sampleRate == 96_000.0)
        #expect(snapshot.peakNormalizedLevel == 0.85)
        #expect(!snapshot.isSilent)
        #expect(snapshot.cells.allSatisfy { $0 == 0.85 })

        // Reading again without another publish reports no new frame.
        #expect(!buffer.readLatest(into: &snapshot))

        // latestSnapshot reflects current state without clearing data.
        let latest = buffer.latestSnapshot()
        #expect(latest.frameSequence == 2)
        #expect(latest.cells.allSatisfy { $0 == 0.85 })
    }

    @Test("Concurrent producer and consumer observe zero frame tearing and monotonic sequences")
    func concurrentProducerConsumerNoTearing() async {
        let config = SpatialSpectrumGridConfiguration(panColumns: 21, frequencyBands: 16)
        let buffer = SpatialSpectrumBuffer(configuration: config)
        let totalIterations = 4_000

        let producer = Task.detached(priority: .userInitiated) {
            for frame in 1...totalIterations {
                let marker = Float(frame % 997 + 1) / 1_000.0
                buffer.writeRealtime { cells in
                    for i in cells.indices {
                        cells[i] = marker
                    }
                    return (sampleRate: 48_000.0, peakNormalizedLevel: marker)
                }
            }
        }

        let consumer = Task.detached(priority: .userInitiated) { () -> (consumed: Int, torn: Int, nonMonotonic: Int) in
            var snapshot = SpatialSpectrumSnapshot.silent(configuration: config)
            var lastSequence: UInt64 = 0
            var consumed = 0
            var torn = 0
            var nonMonotonic = 0

            while lastSequence < UInt64(totalIterations) {
                if buffer.readLatest(into: &snapshot) {
                    consumed += 1
                    if snapshot.frameSequence <= lastSequence {
                        nonMonotonic += 1
                    }
                    lastSequence = snapshot.frameSequence
                    let expected = snapshot.peakNormalizedLevel
                    for value in snapshot.cells where abs(value - expected) > 1e-6 {
                        torn += 1
                        break
                    }
                } else {
                    await Task.yield()
                }
            }
            return (consumed, torn, nonMonotonic)
        }

        await producer.value
        let stats = await consumer.value

        #expect(stats.consumed > 0)
        #expect(stats.torn == 0)
        #expect(stats.nonMonotonic == 0)
    }
}
