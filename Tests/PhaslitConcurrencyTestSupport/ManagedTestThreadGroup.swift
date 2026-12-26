import Foundation

/// Thread-safe one-shot container that releases its closure before returning from execution.
///
/// Storing closures inside this heap box instead of capturing them directly in `Thread { ... }`
/// ensures that strong references captured by the closure are dropped before completion signals
/// fire or the underlying `Thread` object is deallocated.
private final class OneShotWorkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?

    init(_ work: @escaping @Sendable () -> Void) {
        self.work = work
    }

    func executeAndRelease() {
        lock.lock()
        let current = work
        work = nil
        lock.unlock()
        current?()
    }
}

/// Manages test background threads with deterministic closure release and join synchronization.
///
/// Each spawned thread executes its body inside an `autoreleasepool`, drops the body closure's
/// strong references via a one-shot heap box, and only then runs `onComplete` and leaves the
/// internal `DispatchGroup`. Tests that verify deallocation via `weak` references should call
/// `waitAll(timeout:)` before asserting deallocation or rely on `onComplete` signaling.
public final class ManagedTestThreadGroup: @unchecked Sendable {
    private let group = DispatchGroup()
    private let afterCompletionHook: (@Sendable () -> Void)?

    /// Creates a new thread group with default behavior.
    public convenience init() {
        self.init(afterCompletionHook: nil)
    }

    /// Creates a thread group with an internal hook invoked after `onComplete` and before `group.leave()`.
    internal init(afterCompletionHook: (@Sendable () -> Void)?) {
        self.afterCompletionHook = afterCompletionHook
    }

    /// Launches a background thread tracked by this group.
    ///
    /// - Parameters:
    ///   - name: Optional thread name for debugging diagnostics.
    ///   - onComplete: Optional callback invoked after the body closure has been executed and released.
    ///   - body: Work executed on the spawned thread.
    public func spawn(
        name: String? = nil,
        onComplete: (@Sendable () -> Void)? = nil,
        body: @escaping @Sendable () -> Void
    ) {
        group.enter()
        let workBox = OneShotWorkBox(body)
        let completionBox = onComplete.map(OneShotWorkBox.init)
        let hook = afterCompletionHook
        let threadGroup = group

        let thread = Thread {
            autoreleasepool {
                workBox.executeAndRelease()
            }
            autoreleasepool {
                completionBox?.executeAndRelease()
            }
            hook?()
            threadGroup.leave()
        }
        if let name {
            thread.name = name
        }
        thread.start()
    }

    /// Waits until all spawned threads have executed, released their closures, and exited their work scope.
    ///
    /// - Parameter timeout: Maximum duration to wait, in seconds.
    /// - Returns: `true` if all tracked threads completed before the timeout expired.
    @discardableResult
    public func waitAll(timeout: TimeInterval = 5.0) -> Bool {
        group.wait(timeout: .now() + timeout) == .success
    }

    /// Waits for all spawned threads to finish and traps on timeout to prevent dangling background threads.
    public func waitAllOrFail(
        timeout: TimeInterval = 5.0,
        message: @autoclosure () -> String = "ManagedTestThreadGroup background thread failed to terminate"
    ) {
        guard waitAll(timeout: timeout) else {
            preconditionFailure(message())
        }
    }
}
