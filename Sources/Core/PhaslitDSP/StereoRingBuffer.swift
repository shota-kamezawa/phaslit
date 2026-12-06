import Foundation

/// Real-time safe fixed-capacity planar stereo ring buffer.
///
/// All backing storage is allocated once during initialization. Every read, write, peek, discard,
/// and reset operation runs without heap allocations, locks, or Swift ARC traffic, making it safe
/// for use on Core Audio real-time IO threads.
public final class StereoRingBuffer: @unchecked Sendable {
    /// Maximum number of stereo frames the buffer can hold simultaneously.
    public let capacity: Int

    private let leftStorage: UnsafeMutablePointer<Float>
    private let rightStorage: UnsafeMutablePointer<Float>
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0

    /// Creates a fixed-capacity stereo ring buffer.
    ///
    /// - Parameter capacity: Maximum number of stereo frames (clamped to at least 1).
    public init(capacity: Int) {
        let clampedCapacity = max(1, capacity)
        self.capacity = clampedCapacity
        self.leftStorage = UnsafeMutablePointer<Float>.allocate(capacity: clampedCapacity)
        self.rightStorage = UnsafeMutablePointer<Float>.allocate(capacity: clampedCapacity)
        self.leftStorage.initialize(repeating: 0, count: clampedCapacity)
        self.rightStorage.initialize(repeating: 0, count: clampedCapacity)
    }

    deinit {
        leftStorage.deallocate()
        rightStorage.deallocate()
    }

    /// Number of stereo frames currently available to read.
    public var availableToRead: Int {
        count
    }

    /// Number of stereo frames that can currently be written without overflowing.
    public var availableToWrite: Int {
        capacity - count
    }

    /// Whether the buffer contains no readable frames.
    public var isEmpty: Bool {
        count == 0
    }

    /// Whether the buffer has reached its full capacity.
    public var isFull: Bool {
        count == capacity
    }

    /// Clears all buffered frames and zeroes backing memory.
    public func reset() {
        readIndex = 0
        writeIndex = 0
        count = 0
        let byteCount = capacity * MemoryLayout<Float>.size
        memset(leftStorage, 0, byteCount)
        memset(rightStorage, 0, byteCount)
    }

    /// Appends up to `frameCount` planar stereo frames into the buffer.
    ///
    /// If fewer than `frameCount` slots are free, only the available space is written.
    /// - Returns: The number of frames actually written.
    @discardableResult
    public func write(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0 else {
            return 0
        }
        let toWrite = min(frameCount, capacity - count)
        guard toWrite > 0 else {
            return 0
        }

        let floatSize = MemoryLayout<Float>.size
        let firstPart = min(toWrite, capacity - writeIndex)
        let secondPart = toWrite - firstPart

        memcpy(leftStorage.advanced(by: writeIndex), left, firstPart * floatSize)
        memcpy(rightStorage.advanced(by: writeIndex), right, firstPart * floatSize)

        if secondPart > 0 {
            memcpy(leftStorage, left.advanced(by: firstPart), secondPart * floatSize)
            memcpy(rightStorage, right.advanced(by: firstPart), secondPart * floatSize)
        }

        let nextWrite = writeIndex + toWrite
        writeIndex = nextWrite >= capacity ? nextWrite - capacity : nextWrite
        count += toWrite
        return toWrite
    }

    /// Appends up to `frameCount` zero-valued stereo frames into the buffer.
    ///
    /// - Returns: The number of silent frames actually written.
    @discardableResult
    public func writeSilence(frameCount: Int) -> Int {
        guard frameCount > 0 else {
            return 0
        }
        let toWrite = min(frameCount, capacity - count)
        guard toWrite > 0 else {
            return 0
        }

        let floatSize = MemoryLayout<Float>.size
        let firstPart = min(toWrite, capacity - writeIndex)
        let secondPart = toWrite - firstPart

        memset(leftStorage.advanced(by: writeIndex), 0, firstPart * floatSize)
        memset(rightStorage.advanced(by: writeIndex), 0, firstPart * floatSize)

        if secondPart > 0 {
            memset(leftStorage, 0, secondPart * floatSize)
            memset(rightStorage, 0, secondPart * floatSize)
        }

        let nextWrite = writeIndex + toWrite
        writeIndex = nextWrite >= capacity ? nextWrite - capacity : nextWrite
        count += toWrite
        return toWrite
    }

    /// Copies up to `frameCount` planar stereo frames from the front of the buffer without
    /// advancing the read position.
    ///
    /// - Returns: The number of frames actually copied.
    @discardableResult
    public func peek(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0 else {
            return 0
        }
        let toPeek = min(frameCount, count)
        guard toPeek > 0 else {
            return 0
        }

        let floatSize = MemoryLayout<Float>.size
        let firstPart = min(toPeek, capacity - readIndex)
        let secondPart = toPeek - firstPart

        memcpy(left, leftStorage.advanced(by: readIndex), firstPart * floatSize)
        memcpy(right, rightStorage.advanced(by: readIndex), firstPart * floatSize)

        if secondPart > 0 {
            memcpy(left.advanced(by: firstPart), leftStorage, secondPart * floatSize)
            memcpy(right.advanced(by: firstPart), rightStorage, secondPart * floatSize)
        }

        return toPeek
    }

    /// Advances the read position by up to `frameCount` frames without copying samples.
    ///
    /// - Returns: The number of frames actually discarded.
    @discardableResult
    public func discard(frameCount: Int) -> Int {
        guard frameCount > 0 else {
            return 0
        }
        let toDiscard = min(frameCount, count)
        guard toDiscard > 0 else {
            return 0
        }

        let nextRead = readIndex + toDiscard
        readIndex = nextRead >= capacity ? nextRead - capacity : nextRead
        count -= toDiscard
        return toDiscard
    }

    /// Reads and removes up to `frameCount` planar stereo frames from the front of the buffer.
    ///
    /// - Returns: The number of frames actually read.
    @discardableResult
    public func read(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        let framesRead = peek(left: left, right: right, frameCount: frameCount)
        discard(frameCount: framesRead)
        return framesRead
    }
}
