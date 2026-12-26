import Foundation
import PhaslitConcurrencyTestSupport
import Testing

@testable import PhaslitConcurrencyTestSupport

private final class LifetimeToken: @unchecked Sendable {}

@Suite("ManagedTestThreadGroup Tests")
struct ManagedTestThreadGroupTests {
    @Test("Drops strong captures before onComplete fires even while the thread is still alive")
    func dropsStrongCapturesBeforeOnCompleteWithScopedOwnership() {
        let bodyStarted = DispatchSemaphore(value: 0)
        let allowBodyFinish = DispatchSemaphore(value: 0)
        let onCompleteFired = DispatchSemaphore(value: 0)
        let allowThreadExit = DispatchSemaphore(value: 0)

        let group = ManagedTestThreadGroup(afterCompletionHook: {
            // Deterministically block the thread after onComplete so Thread teardown cannot hide a leak.
            allowThreadExit.wait()
        })

        weak var weakToken: LifetimeToken?
        do {
            let token = LifetimeToken()
            weakToken = token
            group.spawn(
                name: "test.scoped-release",
                onComplete: {
                    onCompleteFired.signal()
                },
                body: {
                    bodyStarted.signal()
                    allowBodyFinish.wait()
                    withExtendedLifetime(token) {}
                }
            )
        }

        #expect(bodyStarted.wait(timeout: .now() + 5.0) == .success)
        // While the body is running, the closure still holds the only strong reference.
        #expect(weakToken != nil)

        allowBodyFinish.signal()
        #expect(onCompleteFired.wait(timeout: .now() + 5.0) == .success)
        // Even though the Thread is still blocked in afterCompletionHook, the body closure must already be released.
        #expect(weakToken == nil)

        allowThreadExit.signal()
        #expect(group.waitAll(timeout: 5.0))
    }

    @Test("waitAll synchronizes completion and capture release across multiple threads")
    func waitAllSynchronizesMultipleThreads() {
        let group = ManagedTestThreadGroup()
        let startGate = DispatchSemaphore(value: 0)
        let threadCount = 8
        final class LockedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = 0

            func increment() {
                lock.lock()
                storage += 1
                lock.unlock()
            }

            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        final class WeakRef: @unchecked Sendable {
            weak var value: LifetimeToken?
            init(_ value: LifetimeToken) { self.value = value }
        }

        let completed = LockedCounter()
        var weakRefs: [WeakRef] = []
        for index in 0..<threadCount {
            let token = LifetimeToken()
            weakRefs.append(WeakRef(token))
            group.spawn(
                name: "test.multi-\(index)",
                onComplete: {
                    completed.increment()
                },
                body: {
                    startGate.wait()
                    withExtendedLifetime(token) {}
                }
            )
        }

        for _ in 0..<threadCount {
            startGate.signal()
        }

        #expect(group.waitAll(timeout: 5.0))
        #expect(completed.value == threadCount)
        #expect(weakRefs.allSatisfy { $0.value == nil })
    }

    @Test("waitAll returns false while a thread is still blocked and true after it finishes")
    func waitAllTimeoutBehavior() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let group = ManagedTestThreadGroup()

        group.spawn(name: "test.timeout") {
            started.signal()
            release.wait()
        }

        #expect(started.wait(timeout: .now() + 5.0) == .success)
        #expect(!group.waitAll(timeout: 0.05))

        release.signal()
        #expect(group.waitAll(timeout: 5.0))
    }
}
