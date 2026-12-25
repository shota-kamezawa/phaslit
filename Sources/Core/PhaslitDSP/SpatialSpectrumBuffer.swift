import CPhaslitAtomics
import Foundation

/// Configuration for the 2D pan-by-logarithmic-frequency spectrum grid.
public struct SpatialSpectrumGridConfiguration: Sendable, Equatable {
    public static let defaultPanColumns = 41
    public static let defaultFrequencyBands = 32
    public static let defaultMinFrequencyHz: Float = 20.0
    public static let defaultMaxFrequencyHz: Float = 20_000.0
    public static let defaultMinDecibels: Float = -72.0
    public static let defaultMaxDecibels: Float = -6.0

    public let panColumns: Int
    public let frequencyBands: Int
    public let minFrequencyHz: Float
    public let maxFrequencyHz: Float
    public let minDecibels: Float
    public let maxDecibels: Float

    public init(
        panColumns: Int = SpatialSpectrumGridConfiguration.defaultPanColumns,
        frequencyBands: Int = SpatialSpectrumGridConfiguration.defaultFrequencyBands,
        minFrequencyHz: Float = SpatialSpectrumGridConfiguration.defaultMinFrequencyHz,
        maxFrequencyHz: Float = SpatialSpectrumGridConfiguration.defaultMaxFrequencyHz,
        minDecibels: Float = SpatialSpectrumGridConfiguration.defaultMinDecibels,
        maxDecibels: Float = SpatialSpectrumGridConfiguration.defaultMaxDecibels
    ) {
        self.panColumns = panColumns
        self.frequencyBands = frequencyBands
        self.minFrequencyHz = minFrequencyHz
        self.maxFrequencyHz = maxFrequencyHz
        self.minDecibels = minDecibels
        self.maxDecibels = maxDecibels
    }

    /// Total number of cells (`panColumns * frequencyBands`) when valid, or `0`.
    public var cellCount: Int {
        guard isValid else {
            return 0
        }
        return panColumns * frequencyBands
    }

    /// Returns whether all grid dimensions, frequency bounds, and decibel bounds are valid.
    public var isValid: Bool {
        panColumns >= 3
            && frequencyBands >= 2
            && minFrequencyHz.isFinite
            && maxFrequencyHz.isFinite
            && minFrequencyHz > 0.0
            && maxFrequencyHz > minFrequencyHz
            && minDecibels.isFinite
            && maxDecibels.isFinite
            && maxDecibels > minDecibels
    }

    /// Returns a guaranteed-valid configuration, falling back to defaults when invalid.
    public var sanitized: SpatialSpectrumGridConfiguration {
        isValid ? self : SpatialSpectrumGridConfiguration()
    }

    /// Maps a frequency in Hz to a normalized logarithmic Y coordinate in `[0.0, 1.0]`.
    public func normalizedY(forFrequencyHz frequencyHz: Float) -> Double {
        guard frequencyHz.isFinite, isValid else {
            return 0.0
        }
        let minF = Double(minFrequencyHz)
        let maxF = Double(maxFrequencyHz)
        let clamped = min(max(Double(frequencyHz), minF), maxF)
        let ratio = log10(clamped / minF) / log10(maxF / minF)
        return min(max(ratio, 0.0), 1.0)
    }

    /// Maps a normalized logarithmic Y coordinate in `[0.0, 1.0]` back to frequency in Hz.
    public func frequencyHz(forNormalizedY normalizedY: Double) -> Float {
        guard normalizedY.isFinite, isValid else {
            return minFrequencyHz.isFinite ? minFrequencyHz : Self.defaultMinFrequencyHz
        }
        let minF = Double(minFrequencyHz)
        let maxF = Double(maxFrequencyHz)
        let clamped = min(max(normalizedY, 0.0), 1.0)
        let freq = minF * pow(maxF / minF, clamped)
        return min(max(Float(freq), minFrequencyHz), maxFrequencyHz)
    }

    /// Returns the lower, geometric center, and upper frequencies in Hz for the given band index.
    public func bandFrequencyBounds(for bandIndex: Int) -> (lowHz: Float, centerHz: Float, highHz: Float) {
        guard isValid else {
            let fallback = Self.defaultMinFrequencyHz
            return (lowHz: fallback, centerHz: fallback, highHz: fallback)
        }
        let clampedIndex = min(max(bandIndex, 0), frequencyBands - 1)
        let y0 = Double(clampedIndex) / Double(frequencyBands)
        let y1 = Double(clampedIndex + 1) / Double(frequencyBands)
        let yMid = (y0 + y1) * 0.5
        return (
            lowHz: frequencyHz(forNormalizedY: y0),
            centerHz: frequencyHz(forNormalizedY: yMid),
            highHz: frequencyHz(forNormalizedY: y1)
        )
    }

    /// Returns the band index containing `frequencyHz`, or `nil` when out of bounds or invalid.
    public func bandIndex(forFrequencyHz frequencyHz: Float) -> Int? {
        guard frequencyHz.isFinite, isValid else {
            return nil
        }
        guard frequencyHz >= minFrequencyHz, frequencyHz <= maxFrequencyHz else {
            return nil
        }
        let y = normalizedY(forFrequencyHz: frequencyHz)
        let rawIndex = Int(floor(y * Double(frequencyBands)))
        return min(max(rawIndex, 0), frequencyBands - 1)
    }

    /// Maps a stereo pan value in `[-1.0, +1.0]` to a normalized X coordinate in `[0.0, 1.0]`.
    public func normalizedX(forPan pan: Float) -> Double {
        guard pan.isFinite else {
            return 0.5
        }
        let clamped = min(max(Double(pan), -1.0), 1.0)
        return (clamped + 1.0) * 0.5
    }

    /// Maps a normalized X coordinate in `[0.0, 1.0]` back to a stereo pan value in `[-1.0, +1.0]`.
    public func pan(forNormalizedX normalizedX: Double) -> Float {
        guard normalizedX.isFinite else {
            return 0.0
        }
        let clamped = min(max(normalizedX, 0.0), 1.0)
        return Float(clamped * 2.0 - 1.0)
    }

    /// Returns the stereo pan value represented by the center of `column` in `0..<panColumns`.
    public func pan(forColumn column: Int) -> Float {
        guard panColumns > 1 else {
            return 0.0
        }
        let clamped = min(max(column, 0), panColumns - 1)
        return Float((Double(clamped) / Double(panColumns - 1)) * 2.0 - 1.0)
    }

    /// Converts linear full-scale power into a normalized `[0.0, 1.0]` display intensity in dB.
    public func normalizedMagnitude(forPower power: Float) -> Float {
        guard power.isFinite, power > 0.0, isValid else {
            return 0.0
        }
        let db = 10.0 * log10(power)
        guard db.isFinite else {
            return 0.0
        }
        if db <= minDecibels {
            return 0.0
        }
        if db >= maxDecibels {
            return 1.0
        }
        return min(max((db - minDecibels) / (maxDecibels - minDecibels), 0.0), 1.0)
    }
}

/// Immutable UI-consumable snapshot of one 2D pan-by-frequency spectrum frame.
public struct SpatialSpectrumSnapshot: Sendable, Equatable {
    private static let silencePeakThreshold: Float = 0.001

    public let configuration: SpatialSpectrumGridConfiguration
    /// Row-major normalized cell intensities in `[0.0, 1.0]`, indexed by `bandIndex * panColumns + panIndex`.
    public var cells: [Float]
    public var sampleRate: Double
    public var peakNormalizedLevel: Float
    public var frameSequence: UInt64

    public init(
        configuration: SpatialSpectrumGridConfiguration = SpatialSpectrumGridConfiguration(),
        cells: [Float],
        sampleRate: Double = 48_000.0,
        peakNormalizedLevel: Float = 0.0,
        frameSequence: UInt64 = 0
    ) {
        let validConfig = configuration.sanitized
        self.configuration = validConfig
        if cells.count == validConfig.cellCount {
            self.cells = cells
        } else {
            self.cells = [Float](repeating: 0.0, count: validConfig.cellCount)
        }
        self.sampleRate = sampleRate
        self.peakNormalizedLevel = peakNormalizedLevel
        self.frameSequence = frameSequence
    }

    /// Returns `true` when no visible signal energy is present in this snapshot.
    public var isSilent: Bool {
        !peakNormalizedLevel.isFinite || peakNormalizedLevel <= Self.silencePeakThreshold
    }

    /// Safely accesses the cell intensity at `(panIndex, bandIndex)`.
    public func value(panIndex: Int, bandIndex: Int) -> Float {
        guard panIndex >= 0, panIndex < configuration.panColumns,
            bandIndex >= 0, bandIndex < configuration.frequencyBands
        else {
            return 0.0
        }
        let index = bandIndex * configuration.panColumns + panIndex
        guard index < cells.count else {
            return 0.0
        }
        return cells[index]
    }

    /// Creates a zero-filled silent snapshot for the given grid configuration.
    public static func silent(
        configuration: SpatialSpectrumGridConfiguration = SpatialSpectrumGridConfiguration()
    ) -> SpatialSpectrumSnapshot {
        let validConfig = configuration.sanitized
        return SpatialSpectrumSnapshot(
            configuration: validConfig,
            cells: [Float](repeating: 0.0, count: validConfig.cellCount),
            sampleRate: 48_000.0,
            peakNormalizedLevel: 0.0,
            frameSequence: 0
        )
    }
}

/// Lock-free, wait-free SPSC triple buffer for transferring 2D spectrum snapshots from the
/// real-time audio thread to the UI thread without heap allocations or locks on the producer side.
///
/// Strict single-producer contract: callers must ensure at most one audio producer thread invokes
/// `writeRealtime(_:)` at any time. When a buffer instance is shared across engines, this invariant
/// is enforced by `ProcessTapAudioEngine` lifecycle synchronization (waiting for in-flight
/// reconfiguration and disconnect teardowns) and `AudioInputCoordinator` mode exclusivity.
public final class SpatialSpectrumBuffer: @unchecked Sendable {
    private static let slotCount = 3

    public let configuration: SpatialSpectrumGridConfiguration

    private let cellCount: Int
    private let tripleBufferState: UnsafeMutablePointer<PhaslitTripleBufferState>
    private let slotStorage: UnsafeMutablePointer<Float>
    private let slotSampleRates: UnsafeMutablePointer<Double>
    private let slotPeakLevels: UnsafeMutablePointer<Float>
    private let slotSequences: UnsafeMutablePointer<UInt64>
    private var nextSequence: UInt64 = 0
    private let readerLock = NSLock()

    public init(configuration: SpatialSpectrumGridConfiguration = SpatialSpectrumGridConfiguration()) {
        let validConfig = configuration.sanitized
        let cellCount = validConfig.cellCount

        self.configuration = validConfig
        self.cellCount = cellCount

        self.tripleBufferState = UnsafeMutablePointer<PhaslitTripleBufferState>.allocate(capacity: 1)
        phaslit_triple_buffer_init(self.tripleBufferState)

        self.slotStorage = UnsafeMutablePointer<Float>.allocate(capacity: Self.slotCount * cellCount)
        self.slotStorage.initialize(repeating: 0.0, count: Self.slotCount * cellCount)

        self.slotSampleRates = UnsafeMutablePointer<Double>.allocate(capacity: Self.slotCount)
        self.slotSampleRates.initialize(repeating: 48_000.0, count: Self.slotCount)

        self.slotPeakLevels = UnsafeMutablePointer<Float>.allocate(capacity: Self.slotCount)
        self.slotPeakLevels.initialize(repeating: 0.0, count: Self.slotCount)

        self.slotSequences = UnsafeMutablePointer<UInt64>.allocate(capacity: Self.slotCount)
        self.slotSequences.initialize(repeating: 0, count: Self.slotCount)
    }

    deinit {
        tripleBufferState.deallocate()
        slotStorage.deallocate()
        slotSampleRates.deallocate()
        slotPeakLevels.deallocate()
        slotSequences.deallocate()
    }

    /// Wait-free flag indicating whether a UI consumer is currently rendering snapshots.
    public var isConsumerActive: Bool {
        phaslit_triple_buffer_is_active(tripleBufferState)
    }

    /// Enables or disables spectrum analysis from the UI thread.
    public func setConsumerActive(_ active: Bool) {
        phaslit_triple_buffer_set_active(tripleBufferState, active)
    }

    /// Wait-free, lock-free snapshot publication invoked from the real-time audio thread.
    ///
    /// Performs zero heap allocations, zero locks, and zero ARC traffic.
    /// Must never be called concurrently from multiple producer threads (strict SPSC contract).
    public func writeRealtime(
        _ writer: (UnsafeMutableBufferPointer<Float>) -> (sampleRate: Double, peakNormalizedLevel: Float)
    ) {
        let writeSlot = Int(phaslit_triple_buffer_write_index(tripleBufferState))
        let basePtr = slotStorage.advanced(by: writeSlot * cellCount)
        let bufferPointer = UnsafeMutableBufferPointer(start: basePtr, count: cellCount)
        let metadata = writer(bufferPointer)

        nextSequence &+= 1
        slotSampleRates[writeSlot] = metadata.sampleRate
        slotPeakLevels[writeSlot] = metadata.peakNormalizedLevel
        slotSequences[writeSlot] = nextSequence

        _ = phaslit_triple_buffer_publish(tripleBufferState)
    }

    /// Consumes the latest published frame into `snapshot` if one is available.
    ///
    /// Returns `true` when `snapshot` was updated with a newly published frame, or `false` if no
    /// new frame has been published since the previous read. Safe to call from non-real-time threads.
    @discardableResult
    public func readLatest(into snapshot: inout SpatialSpectrumSnapshot) -> Bool {
        readerLock.lock()
        defer { readerLock.unlock() }

        var readSlot: UInt32 = 0
        guard phaslit_triple_buffer_try_consume(tripleBufferState, &readSlot) else {
            return false
        }

        copySlot(Int(readSlot), into: &snapshot)
        return true
    }

    /// Returns a snapshot of the most recently consumed (or newly available) frame.
    public func latestSnapshot() -> SpatialSpectrumSnapshot {
        readerLock.lock()
        defer { readerLock.unlock() }

        var readSlot: UInt32 = 0
        _ = phaslit_triple_buffer_try_consume(tripleBufferState, &readSlot)

        var snapshot = SpatialSpectrumSnapshot.silent(configuration: configuration)
        copySlot(Int(readSlot), into: &snapshot)
        return snapshot
    }

    private func copySlot(_ slot: Int, into snapshot: inout SpatialSpectrumSnapshot) {
        if snapshot.cells.count != cellCount {
            snapshot.cells = [Float](repeating: 0.0, count: cellCount)
        }
        let srcPtr = slotStorage.advanced(by: slot * cellCount)
        snapshot.cells.withUnsafeMutableBufferPointer { dst in
            if let baseAddress = dst.baseAddress {
                memcpy(baseAddress, srcPtr, cellCount * MemoryLayout<Float>.size)
            }
        }
        snapshot.sampleRate = slotSampleRates[slot]
        snapshot.peakNormalizedLevel = slotPeakLevels[slot]
        snapshot.frameSequence = slotSequences[slot]
    }
}
