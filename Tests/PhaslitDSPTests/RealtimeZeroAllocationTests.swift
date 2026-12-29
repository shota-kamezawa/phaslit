import Darwin
import Foundation
import PhaslitAllocationTracker
import PhaslitConcurrencyTestSupport
import PhaslitDSP
import Testing

private protocol MetaExistentialProtocol {
    func sum() -> Int
}

private struct LargeMetaStruct: MetaExistentialProtocol {
    var a: Int
    var b: Int
    var c: Int
    var d: Int
    var e: Int

    func sum() -> Int {
        a &+ b &+ c &+ d &+ e
    }
}

private final class MetaHeapObject {
    var value: Int

    init(value: Int) {
        self.value = value
    }
}

private final class AllocationEscapeSink: @unchecked Sendable {
    private let lock = NSLock()
    var lastAddress: UInt = 0
    var retainedObject: AnyObject?

    @inline(never)
    func escape(_ pointer: UnsafeMutableRawPointer?) {
        lock.lock()
        lastAddress = UInt(bitPattern: pointer)
        lock.unlock()
    }

    @inline(never)
    func escapeObject(_ object: AnyObject) {
        lock.lock()
        retainedObject = object
        lock.unlock()
    }

    func reset() {
        lock.lock()
        lastAddress = 0
        retainedObject = nil
        lock.unlock()
    }
}

@inline(never)
private func boxLargeStruct(_ value: LargeMetaStruct) -> any MetaExistentialProtocol {
    value
}

private final class ThreadIsolationWorkerState: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldStop = false
    private var completed = 0

    func requestStop() {
        lock.lock()
        shouldStop = true
        lock.unlock()
    }

    func isStopRequested() -> Bool {
        lock.lock()
        let value = shouldStop
        lock.unlock()
        return value
    }

    func recordIteration() {
        lock.lock()
        completed &+= 1
        lock.unlock()
    }

    var iterationCount: Int {
        lock.lock()
        let value = completed
        lock.unlock()
        return value
    }
}

@Suite("RealtimeAllocationTracker Compatibility")
struct RealtimeAllocationTrackerCompatibilityTests {
    @Test("measure executes closure and returns its value regardless of sanitizer mode")
    func measureWorksUnderAllBuildModes() {
        let outcome = RealtimeAllocationTracker.measureResult { 21 * 2 }
        #expect(outcome.result == 42)
        if !RealtimeAllocationTracker.isSupported {
            #expect(outcome.metrics.allocations == 0)
            #expect(outcome.metrics.deallocations == 0)
            #expect(outcome.metrics.allocatedBytes == 0)
        }
    }
}

@Suite("DSP Realtime Zero-Allocation Tests", .enabled(if: RealtimeAllocationTracker.isSupported))
struct DSPRealtimeZeroAllocationTests {
    @Test("Meta-test detects intentional C heap allocations and deallocations")
    func detectsCHeapAllocations() {
        let sink = AllocationEscapeSink()
        defer { sink.reset() }

        let metrics = RealtimeAllocationTracker.measure {
            let p1 = malloc(64)
            sink.escape(p1)
            let p2 = calloc(4, 32)
            sink.escape(p2)
            let p3 = realloc(p1, 256)
            sink.escape(p3)
            free(p3)
            free(p2)
        }

        #expect(metrics.allocations >= 3)
        #expect(metrics.deallocations >= 3)
        #expect(metrics.allocatedBytes >= 64 + 128 + 256)
        #expect(metrics.hasHeapActivity)
    }

    @Test("Meta-test detects Swift class, Array, and existential boxing allocations")
    func detectsSwiftHeapAllocations() {
        let sink = AllocationEscapeSink()
        defer { sink.reset() }

        let classOutcome = RealtimeAllocationTracker.measureResult { () -> Int in
            let object = MetaHeapObject(value: 7)
            sink.escapeObject(object)
            return object.value
        }
        #expect(classOutcome.result == 7)
        #expect(classOutcome.metrics.allocations > 0)

        let arrayOutcome = RealtimeAllocationTracker.measureResult { () -> Float in
            var values = [Float](repeating: 1.0, count: 512)
            values[0] = 2.0
            values.withUnsafeMutableBufferPointer { buffer in
                sink.escape(UnsafeMutableRawPointer(buffer.baseAddress))
            }
            return values[0]
        }
        #expect(arrayOutcome.result == 2.0)
        #expect(arrayOutcome.metrics.allocations > 0)

        let existentialOutcome = RealtimeAllocationTracker.measureResult { () -> Int in
            let boxed = boxLargeStruct(LargeMetaStruct(a: 1, b: 2, c: 3, d: 4, e: 5))
            return boxed.sum()
        }
        #expect(existentialOutcome.result == 15)
        #expect(existentialOutcome.metrics.allocations > 0)
    }

    @Test("Meta-test reports zero allocations for pre-allocated pointer work")
    func zeroAllocationBaseline() {
        let count = 256
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0.0, count: count)

        let metrics = RealtimeAllocationTracker.measure {
            var index = 0
            while index < count {
                buffer[index] = Float(index) * 0.5
                index &+= 1
            }
        }

        #expect(metrics.allocations == 0)
        #expect(metrics.deallocations == 0)
        #expect(metrics.allocatedBytes == 0)
        #expect(!metrics.hasHeapActivity)
        #expect(buffer[count - 1] == Float(count - 1) * 0.5)
    }

    @Test("Meta-test isolates allocations from concurrent worker threads")
    func threadIsolationIgnoresOtherThreads() {
        let state = ThreadIsolationWorkerState()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let threads = ManagedTestThreadGroup()
        defer { threads.waitAllOrFail() }

        threads.spawn(
            onComplete: { finished.signal() },
            body: {
                started.signal()
                while !state.isStopRequested() {
                    if let ptr = malloc(128) {
                        memset(ptr, 1, 128)
                        free(ptr)
                    }
                    state.recordIteration()
                }
            }
        )

        started.wait()
        // Allow worker thread to accumulate allocations before opening the measured scope.
        usleep(10_000)

        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0.0, count: 512)

        let metrics = RealtimeAllocationTracker.measure {
            var round = 0
            while round < 200 {
                var index = 0
                while index < 512 {
                    buffer[index] = Float(index &+ round) * 0.001
                    index &+= 1
                }
                round &+= 1
            }
        }

        // Wait briefly so worker is guaranteed to have executed many allocations during the window.
        usleep(10_000)
        state.requestStop()
        finished.wait()
        #expect(threads.waitAll())

        #expect(state.iterationCount > 100)
        #expect(metrics.allocations == 0)
        #expect(metrics.deallocations == 0)
        #expect(metrics.allocatedBytes == 0)
    }

    @Test("Meta-test propagates inner scope allocations to outer enclosing scope")
    func nestedScopePropagation() {
        let sink = AllocationEscapeSink()
        defer { sink.reset() }

        var innerMetrics = AllocationMetrics(allocations: 0, deallocations: 0, allocatedBytes: 0)
        let outerMetrics = RealtimeAllocationTracker.measure {
            innerMetrics = RealtimeAllocationTracker.measure {
                let ptr = malloc(96)
                sink.escape(ptr)
                free(ptr)
            }
        }

        #expect(innerMetrics.allocations > 0)
        #expect(innerMetrics.deallocations > 0)
        #expect(outerMetrics.allocations >= innerMetrics.allocations)
        #expect(outerMetrics.deallocations >= innerMetrics.deallocations)
        #expect(outerMetrics.allocatedBytes >= innerMetrics.allocatedBytes)
    }

    @Test("StereoSTFTPipeline with SpatialIsolationProcessor and active spectrum analyzer performs zero allocations")
    func stftPipelineWithSpatialIsolationProcessorZeroAllocations() throws {
        let sampleRate = 48_000.0
        let blockSize = 512
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(
                pan: -0.25,
                width: 0.6,
                mode: .isolate,
                depth: 0.85,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 180,
                lpfEnabled: true,
                lpfFrequencyHz: 8_000,
                makeupGainDb: 6.0
            )
        )
        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: DSPConfiguration.defaultFFTSize,
            sampleRate: sampleRate,
            buffer: spectrumBuffer
        )
        let processor: any StereoSpectralProcessor = SpatialIsolationProcessor(
            parameterStore: parameterStore,
            smoothingFactor: SpatialIsolationProcessor.defaultSmoothingFactor,
            spectrumAnalyzer: analyzer,
            fftSize: DSPConfiguration.defaultFFTSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        let inLeft = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let inRight = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        defer {
            inLeft.deallocate()
            inRight.deallocate()
            outLeft.deallocate()
            outRight.deallocate()
        }

        var sampleIndex = 0
        while sampleIndex < blockSize {
            let t = Double(sampleIndex) / sampleRate
            inLeft[sampleIndex] = Float(0.85 * sin(2.0 * Double.pi * 440.0 * t))
            inRight[sampleIndex] = Float(0.65 * sin(2.0 * Double.pi * 1_200.0 * t))
            outLeft[sampleIndex] = 0.0
            outRight[sampleIndex] = 0.0
            sampleIndex &+= 1
        }

        // Warm up caches and fill STFT latency buffer.
        var warmup = 0
        while warmup < 8 {
            pipeline.process(
                inputLeft: UnsafePointer(inLeft),
                inputRight: UnsafePointer(inRight),
                outputLeft: outLeft,
                outputRight: outRight,
                frameCount: blockSize
            )
            warmup &+= 1
        }

        let steadyMetrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 16 {
                pipeline.process(
                    inputLeft: UnsafePointer(inLeft),
                    inputRight: UnsafePointer(inRight),
                    outputLeft: outLeft,
                    outputRight: outRight,
                    frameCount: blockSize
                )
                block &+= 1
            }
        }

        #expect(steadyMetrics.allocations == 0)
        #expect(steadyMetrics.deallocations == 0)
        #expect(steadyMetrics.allocatedBytes == 0)

        // Update parameters lock-free to cover cut mode + mono monitoring across reset.
        parameterStore.store(
            SpatialParameters(
                pan: 0.2,
                width: 0.4,
                mode: .cut,
                depth: 1.0,
                monoMonitor: true,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 250,
                lpfEnabled: true,
                lpfFrequencyHz: 6_000,
                makeupGainDb: 9.0
            )
        )

        let resetMetrics = RealtimeAllocationTracker.measure {
            pipeline.reset()
            var block = 0
            while block < 8 {
                pipeline.process(
                    inputLeft: UnsafePointer(inLeft),
                    inputRight: UnsafePointer(inRight),
                    outputLeft: outLeft,
                    outputRight: outRight,
                    frameCount: blockSize
                )
                block &+= 1
            }
        }

        #expect(resetMetrics.allocations == 0)
        #expect(resetMetrics.deallocations == 0)
        #expect(resetMetrics.allocatedBytes == 0)

        var maxAbs: Float = 0.0
        var checkIndex = 0
        while checkIndex < blockSize {
            let l = outLeft[checkIndex]
            let r = outRight[checkIndex]
            #expect(l.isFinite)
            #expect(r.isFinite)
            maxAbs = max(maxAbs, abs(l), abs(r))
            checkIndex &+= 1
        }
        #expect(maxAbs > 0.0)
        #expect(maxAbs <= 1.0)
        #expect(spectrumBuffer.latestSnapshot().frameSequence > 0)
    }

    @Test("StereoSTFTPipeline with Motion axis and live axis switching performs zero allocations")
    func stftPipelineWithMotionAxisZeroAllocations() throws {
        let sampleRate = 48_000.0
        let blockSize = 512
        let parameterStore = SpatialParameterStore(
            initial: SpatialParameters(
                pan: 0.68,
                width: 0.68,
                mode: .isolate,
                axis: .motion,
                depth: 0.95,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 180.0
            )
        )
        let spectrumBuffer = SpatialSpectrumBuffer()
        spectrumBuffer.setConsumerActive(true)
        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: DSPConfiguration.defaultFFTSize,
            sampleRate: sampleRate,
            buffer: spectrumBuffer
        )
        let processor: any StereoSpectralProcessor = SpatialIsolationProcessor(
            parameterStore: parameterStore,
            smoothingFactor: SpatialIsolationProcessor.defaultSmoothingFactor,
            spectrumAnalyzer: analyzer,
            fftSize: DSPConfiguration.defaultFFTSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: DSPConfiguration(),
            sampleRate: sampleRate,
            spectralProcessor: processor
        )

        let inLeft = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let inRight = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        defer {
            inLeft.deallocate()
            inRight.deallocate()
            outLeft.deallocate()
            outRight.deallocate()
        }

        var sampleIndex = 0
        while sampleIndex < blockSize {
            let t = Double(sampleIndex) / sampleRate
            let value = Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
            inLeft[sampleIndex] = value
            inRight[sampleIndex] = value
            outLeft[sampleIndex] = 0.0
            outRight[sampleIndex] = 0.0
            sampleIndex &+= 1
        }

        // Warm up caches and fill sliding median windows.
        var warmup = 0
        while warmup < 8 {
            pipeline.process(
                inputLeft: UnsafePointer(inLeft),
                inputRight: UnsafePointer(inRight),
                outputLeft: outLeft,
                outputRight: outRight,
                frameCount: blockSize
            )
            warmup &+= 1
        }

        let motionMetrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 16 {
                pipeline.process(
                    inputLeft: UnsafePointer(inLeft),
                    inputRight: UnsafePointer(inRight),
                    outputLeft: outLeft,
                    outputRight: outRight,
                    frameCount: blockSize
                )
                block &+= 1
            }
        }

        #expect(motionMetrics.allocations == 0)
        #expect(motionMetrics.deallocations == 0)
        #expect(motionMetrics.allocatedBytes == 0)

        // Toggle axis back to space and reset inside zero-allocation scope.
        parameterStore.update { $0.axis = .space }
        let switchMetrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 8 {
                pipeline.process(
                    inputLeft: UnsafePointer(inLeft),
                    inputRight: UnsafePointer(inRight),
                    outputLeft: outLeft,
                    outputRight: outRight,
                    frameCount: blockSize
                )
                block &+= 1
            }
            pipeline.reset()
            pipeline.process(
                inputLeft: UnsafePointer(inLeft),
                inputRight: UnsafePointer(inRight),
                outputLeft: outLeft,
                outputRight: outRight,
                frameCount: blockSize
            )
        }

        #expect(switchMetrics.allocations == 0)
        #expect(switchMetrics.deallocations == 0)
        #expect(switchMetrics.allocatedBytes == 0)
        #expect(spectrumBuffer.latestSnapshot().frameSequence > 0)
    }

    @Test("StereoClipProtector.process performs zero allocations across transparent, limiting, and non-finite inputs")
    func clipProtectorZeroAllocations() {
        let blockSize = 512
        var protector = StereoClipProtector(sampleRate: 48_000.0, ceiling: 1.0, releaseSeconds: 0.05)

        let left = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        defer {
            left.deallocate()
            right.deallocate()
        }

        var idx = 0
        while idx < blockSize {
            switch idx % 8 {
            case 0:
                left[idx] = 2.5
                right[idx] = -1.8
            case 1:
                left[idx] = .nan
                right[idx] = .infinity
            case 2:
                left[idx] = -.infinity
                right[idx] = 0.4
            default:
                left[idx] = 0.3
                right[idx] = -0.3
            }
            idx &+= 1
        }

        // Warm up once outside measurement.
        protector.process(left: left, right: right, frameCount: blockSize)
        protector.reset()

        let metrics = RealtimeAllocationTracker.measure {
            var block = 0
            while block < 16 {
                protector.process(left: left, right: right, frameCount: blockSize)
                block &+= 1
            }
        }

        #expect(metrics.allocations == 0)
        #expect(metrics.deallocations == 0)
        #expect(metrics.allocatedBytes == 0)

        var checkIndex = 0
        while checkIndex < blockSize {
            #expect(left[checkIndex].isFinite)
            #expect(right[checkIndex].isFinite)
            #expect(abs(left[checkIndex]) <= protector.ceiling)
            #expect(abs(right[checkIndex]) <= protector.ceiling)
            checkIndex &+= 1
        }
    }
}
