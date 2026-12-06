import Foundation

/// Repeating main-run-loop timer that invalidates itself when released.
final class PlaybackPositionTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    deinit {
        stop()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    /// Schedules `handler` on the main run loop (including event-tracking modes) unless already running.
    func start(interval: TimeInterval, handler: @escaping @MainActor () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else {
            return
        }
        let newTimer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    func stop() {
        lock.lock()
        let current = timer
        timer = nil
        lock.unlock()
        current?.invalidate()
    }
}
