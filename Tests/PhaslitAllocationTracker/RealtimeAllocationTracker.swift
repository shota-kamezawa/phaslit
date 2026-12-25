import CPhaslitAllocationTracker

/// Thread-scoped heap allocation counts captured during a measured synchronous block.
public struct AllocationMetrics: Equatable, Sendable {
    public let allocations: UInt64
    public let deallocations: UInt64
    public let allocatedBytes: UInt64

    public init(allocations: UInt64, deallocations: UInt64, allocatedBytes: UInt64) {
        self.allocations = allocations
        self.deallocations = deallocations
        self.allocatedBytes = allocatedBytes
    }

    public var hasHeapActivity: Bool {
        allocations > 0 || deallocations > 0
    }
}

/// Test-only helper that measures heap allocations performed on the current OS thread.
///
/// Uses a `malloc_logger` hook in `CPhaslitAllocationTracker` backed by `pthread_getspecific` so
/// allocations on concurrent test worker threads are excluded. Automatically disables itself when
/// built under AddressSanitizer or ThreadSanitizer, where sanitizer allocators replace `malloc`.
public enum RealtimeAllocationTracker {
    /// Returns `true` when thread-scoped `malloc_logger` tracking is active in this build.
    public static var isSupported: Bool {
        phaslit_allocation_tracker_is_supported()
    }

    /// Executes `body` synchronously on the current thread and returns its result alongside the
    /// heap allocation metrics recorded on this thread.
    @discardableResult
    public static func measureResult<Result>(
        _ body: () throws -> Result
    ) rethrows -> (result: Result, metrics: AllocationMetrics) {
        var scope = PhaslitAllocationScope()
        var captured = PhaslitAllocationMetrics()
        let result = try withUnsafeMutablePointer(to: &scope) { scopePointer in
            phaslit_allocation_tracker_begin(scopePointer)
            defer {
                captured = phaslit_allocation_tracker_end(scopePointer)
            }
            return try body()
        }
        return (
            result: result,
            metrics: AllocationMetrics(
                allocations: captured.allocations,
                deallocations: captured.deallocations,
                allocatedBytes: captured.allocated_bytes
            )
        )
    }

    /// Executes `body` synchronously on the current thread and returns the heap allocation metrics
    /// recorded on this thread.
    @discardableResult
    public static func measure(_ body: () throws -> Void) rethrows -> AllocationMetrics {
        try measureResult(body).metrics
    }
}
