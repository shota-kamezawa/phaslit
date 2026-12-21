import Testing

@testable import PhaslitDSP

@Suite("StereoRingBuffer Tests")
struct StereoRingBufferTests {
    @Test("Initial state is empty with full write capacity")
    func initialState() {
        let ring = StereoRingBuffer(capacity: 8)
        #expect(ring.capacity == 8)
        #expect(ring.availableToRead == 0)
        #expect(ring.availableToWrite == 8)
        #expect(ring.isEmpty)
        #expect(!ring.isFull)
    }

    @Test("Write and read preserve independent stereo channels across wrap-around boundaries")
    func writeAndReadWrapAround() {
        let ring = StereoRingBuffer(capacity: 6)

        let left1: [Float] = [1, 2, 3, 4]
        let right1: [Float] = [-1, -2, -3, -4]
        let written1 = left1.withUnsafeBufferPointer { lPtr in
            right1.withUnsafeBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.write(left: lBase, right: rBase, frameCount: 4)
            }
        }
        #expect(written1 == 4)
        #expect(ring.availableToRead == 4)
        #expect(ring.availableToWrite == 2)

        var outLeft = [Float](repeating: 0, count: 3)
        var outRight = [Float](repeating: 0, count: 3)
        let read1 = outLeft.withUnsafeMutableBufferPointer { lPtr in
            outRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.read(left: lBase, right: rBase, frameCount: 3)
            }
        }
        #expect(read1 == 3)
        #expect(outLeft == [1, 2, 3])
        #expect(outRight == [-1, -2, -3])
        #expect(ring.availableToRead == 1)

        // Write 5 frames so writeIndex wraps past the end of the 6-frame storage.
        let left2: [Float] = [5, 6, 7, 8, 9]
        let right2: [Float] = [-5, -6, -7, -8, -9]
        let written2 = left2.withUnsafeBufferPointer { lPtr in
            right2.withUnsafeBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.write(left: lBase, right: rBase, frameCount: 5)
            }
        }
        #expect(written2 == 5)
        #expect(ring.isFull)

        var fullLeft = [Float](repeating: 0, count: 6)
        var fullRight = [Float](repeating: 0, count: 6)
        let read2 = fullLeft.withUnsafeMutableBufferPointer { lPtr in
            fullRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.read(left: lBase, right: rBase, frameCount: 6)
            }
        }
        #expect(read2 == 6)
        #expect(fullLeft == [4, 5, 6, 7, 8, 9])
        #expect(fullRight == [-4, -5, -6, -7, -8, -9])
        #expect(ring.isEmpty)
    }

    @Test("Peek reads without consuming and discard advances read index across wrap-around")
    func peekAndDiscardBehavior() {
        let ring = StereoRingBuffer(capacity: 5)

        let leftA: [Float] = [10, 20, 30]
        let rightA: [Float] = [100, 200, 300]
        _ = leftA.withUnsafeBufferPointer { lPtr in
            rightA.withUnsafeBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.write(left: lBase, right: rBase, frameCount: 3)
            }
        }
        #expect(ring.discard(frameCount: 2) == 2)

        let leftB: [Float] = [40, 50, 60, 70]
        let rightB: [Float] = [400, 500, 600, 700]
        _ = leftB.withUnsafeBufferPointer { lPtr in
            rightB.withUnsafeBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.write(left: lBase, right: rBase, frameCount: 4)
            }
        }
        #expect(ring.availableToRead == 5)

        var peekLeft = [Float](repeating: 0, count: 5)
        var peekRight = [Float](repeating: 0, count: 5)
        let peeked = peekLeft.withUnsafeMutableBufferPointer { lPtr in
            peekRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.peek(left: lBase, right: rBase, frameCount: 5)
            }
        }
        #expect(peeked == 5)
        #expect(peekLeft == [30, 40, 50, 60, 70])
        #expect(peekRight == [300, 400, 500, 600, 700])
        // Peek must not consume samples.
        #expect(ring.availableToRead == 5)

        #expect(ring.discard(frameCount: 3) == 3)
        #expect(ring.availableToRead == 2)

        var tailLeft = [Float](repeating: 0, count: 2)
        var tailRight = [Float](repeating: 0, count: 2)
        let tailRead = tailLeft.withUnsafeMutableBufferPointer { lPtr in
            tailRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.read(left: lBase, right: rBase, frameCount: 2)
            }
        }
        #expect(tailRead == 2)
        #expect(tailLeft == [60, 70])
        #expect(tailRight == [600, 700])
    }

    @Test("Clamps partial writes and reads, writes silence, and resets cleanly")
    func boundaryClampingSilenceAndReset() {
        let ring = StereoRingBuffer(capacity: 4)

        let overflowLeft: [Float] = [1, 2, 3, 4, 5, 6]
        let overflowRight: [Float] = [1, 2, 3, 4, 5, 6]
        let written = overflowLeft.withUnsafeBufferPointer { lPtr in
            overflowRight.withUnsafeBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.write(left: lBase, right: rBase, frameCount: 6)
            }
        }
        #expect(written == 4)
        #expect(ring.isFull)

        ring.reset()
        #expect(ring.isEmpty)
        #expect(ring.availableToWrite == 4)

        #expect(ring.writeSilence(frameCount: 3) == 3)
        var outLeft = [Float](repeating: 9.0, count: 5)
        var outRight = [Float](repeating: 9.0, count: 5)
        let readCount = outLeft.withUnsafeMutableBufferPointer { lPtr in
            outRight.withUnsafeMutableBufferPointer { rPtr in
                guard let lBase = lPtr.baseAddress, let rBase = rPtr.baseAddress else {
                    return 0
                }
                return ring.read(left: lBase, right: rBase, frameCount: 5)
            }
        }
        #expect(readCount == 3)
        #expect(Array(outLeft.prefix(3)) == [0.0, 0.0, 0.0])
        #expect(Array(outRight.prefix(3)) == [0.0, 0.0, 0.0])
    }
}
