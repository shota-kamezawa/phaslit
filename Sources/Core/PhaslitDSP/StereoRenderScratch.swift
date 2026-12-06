/// Pre-allocated planar stereo scratch buffers used by audio routers and Audio Units
/// to bridge interleaved or non-interleaved buffers with `StereoSTFTPipeline` without
/// real-time allocations.
public final class StereoRenderScratch: @unchecked Sendable {
    public let capacity: Int
    public let inputLeft: UnsafeMutablePointer<Float>
    public let inputRight: UnsafeMutablePointer<Float>
    public let outputLeft: UnsafeMutablePointer<Float>
    public let outputRight: UnsafeMutablePointer<Float>

    public init(capacity: Int = 4096) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        self.inputLeft = UnsafeMutablePointer<Float>.allocate(capacity: clamped)
        self.inputRight = UnsafeMutablePointer<Float>.allocate(capacity: clamped)
        self.outputLeft = UnsafeMutablePointer<Float>.allocate(capacity: clamped)
        self.outputRight = UnsafeMutablePointer<Float>.allocate(capacity: clamped)
        self.inputLeft.initialize(repeating: 0, count: clamped)
        self.inputRight.initialize(repeating: 0, count: clamped)
        self.outputLeft.initialize(repeating: 0, count: clamped)
        self.outputRight.initialize(repeating: 0, count: clamped)
    }

    deinit {
        inputLeft.deallocate()
        inputRight.deallocate()
        outputLeft.deallocate()
        outputRight.deallocate()
    }
}
