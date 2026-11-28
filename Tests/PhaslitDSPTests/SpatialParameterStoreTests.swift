import Foundation
import Testing
@testable import PhaslitDSP

@Suite("SpatialParameterStore Tests")
struct SpatialParameterStoreTests {
    @Test("Default parameters have valid initial values")
    func defaultParameters() {
        let params = SpatialParameters()
        #expect(params.pan == 0.0)
        #expect(params.width == SpatialParameters.defaultWidth)
        #expect(params.mode == .isolate)
        #expect(params.depth == 1.0)
        #expect(!params.monoMonitor)
        #expect(!params.bypass)
    }

    @Test("Out-of-range and non-finite parameters are safely sanitized")
    func sanitizesOutOfRangeAndNonFiniteValues() {
        let clampedLow = SpatialParameters(pan: -5.0, width: -1.0, mode: .cut, depth: -0.5)
        #expect(clampedLow.pan == SpatialParameters.panRange.lowerBound)
        #expect(clampedLow.width == SpatialParameters.widthRange.lowerBound)
        #expect(clampedLow.depth == SpatialParameters.depthRange.lowerBound)
        #expect(clampedLow.mode == .cut)

        let clampedHigh = SpatialParameters(pan: 10.0, width: 99.0, mode: .isolate, depth: 4.0)
        #expect(clampedHigh.pan == SpatialParameters.panRange.upperBound)
        #expect(clampedHigh.width == SpatialParameters.widthRange.upperBound)
        #expect(clampedHigh.depth == SpatialParameters.depthRange.upperBound)

        let nonFinite = SpatialParameters(pan: .nan, width: .infinity, depth: -.infinity)
        #expect(nonFinite.pan == SpatialParameters.defaultPan)
        #expect(nonFinite.width == SpatialParameters.defaultWidth)
        #expect(nonFinite.depth == SpatialParameters.defaultDepth)

        var mutated = SpatialParameters()
        mutated.pan = .infinity
        mutated.width = 0.0
        mutated.depth = 2.0
        #expect(mutated.pan == SpatialParameters.defaultPan)
        #expect(mutated.width == SpatialParameters.widthRange.lowerBound)
        #expect(mutated.depth == SpatialParameters.depthRange.upperBound)
    }

    @Test("Store and wait-free realtime load round-trip all fields accurately")
    func storeAndRealtimeLoadRoundTrip() {
        let store = SpatialParameterStore()

        let samples: [SpatialParameters] = [
            SpatialParameters(pan: -1.0, width: 0.05, mode: .isolate, depth: 0.0, monoMonitor: false, bypass: false),
            SpatialParameters(pan: -0.5, width: 0.35, mode: .cut, depth: 0.5, monoMonitor: true, bypass: false),
            SpatialParameters(pan: 0.25, width: 1.25, mode: .isolate, depth: 0.75, monoMonitor: false, bypass: true),
            SpatialParameters(pan: 1.0, width: 2.0, mode: .cut, depth: 1.0, monoMonitor: true, bypass: true),
        ]

        for expected in samples {
            store.store(expected)
            #expect(store.load() == expected)
            #expect(store.tryLoadRealtime() == expected)
        }

        let updated = store.update { params in
            params.pan = -0.25
            params.mode = .isolate
            params.bypass = false
        }
        #expect(updated.pan == -0.25)
        #expect(updated.mode == .isolate)
        #expect(!updated.bypass)
        #expect(store.tryLoadRealtime() == updated)
    }

    @Test("Concurrent writer and wait-free realtime reader never observe torn parameter snapshots")
    func concurrentAccessNeverTearsSnapshots() async {
        let profileA = SpatialParameters(
            pan: -0.75,
            width: 0.2,
            mode: .isolate,
            depth: 1.0,
            monoMonitor: false,
            bypass: false
        )
        let profileB = SpatialParameters(
            pan: 0.75,
            width: 1.5,
            mode: .cut,
            depth: 0.25,
            monoMonitor: true,
            bypass: true
        )

        let store = SpatialParameterStore(initial: profileA)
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
}
