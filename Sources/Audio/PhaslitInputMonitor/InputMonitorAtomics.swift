import CPhaslitAtomics
import Foundation

/// Wait-free, lock-free bridge passing monitor gain, channel routing, and mute state from
/// UI / control threads to the real-time Core Audio IOProc thread.
///
/// Writers serialize using an internal non-real-time lock and publish a consistent snapshot
/// through a C11 atomic seqlock (`PhaslitAtomicInputMonitorControl`). Real-time callers invoke
/// `tryLoadRealtime()` or `tryLoadRealtime(from:)` using the raw C pointer with zero locks,
/// zero spins, zero heap allocations, and zero Swift ARC traffic.
package final class InputMonitorControlStore: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<PhaslitAtomicInputMonitorControl>
    private let writerLock = NSLock()
    private var latestWritten: InputMonitorParameters

    package init(initial: InputMonitorParameters = InputMonitorParameters()) {
        self.latestWritten = initial
        self.pointer = UnsafeMutablePointer<PhaslitAtomicInputMonitorControl>.allocate(capacity: 1)
        let encoded = Self.encode(initial)
        phaslit_atomic_input_monitor_control_init(
            self.pointer,
            encoded.gain,
            encoded.routingMode,
            encoded.primaryChannel,
            encoded.secondaryChannel,
            encoded.flags
        )
    }

    deinit {
        pointer.deallocate()
    }

    /// Publishes a new monitor control snapshot for the real-time audio thread.
    ///
    /// Safe to call from any non-real-time thread (such as `@MainActor` UI handlers).
    package func store(_ parameters: InputMonitorParameters) {
        let encoded = Self.encode(parameters)
        writerLock.lock()
        latestWritten = parameters
        phaslit_atomic_input_monitor_control_store(
            pointer,
            encoded.gain,
            encoded.routingMode,
            encoded.primaryChannel,
            encoded.secondaryChannel,
            encoded.flags
        )
        writerLock.unlock()
    }

    /// Atomically transforms and publishes the current monitor control snapshot from a non-real-time thread.
    @discardableResult
    package func update(_ transform: (inout InputMonitorParameters) -> Void) -> InputMonitorParameters {
        writerLock.lock()
        var next = latestWritten
        transform(&next)
        latestWritten = next
        let encoded = Self.encode(next)
        phaslit_atomic_input_monitor_control_store(
            pointer,
            encoded.gain,
            encoded.routingMode,
            encoded.primaryChannel,
            encoded.secondaryChannel,
            encoded.flags
        )
        writerLock.unlock()
        return next
    }

    /// Returns the most recently published parameters for UI / non-real-time inspection.
    package func load() -> InputMonitorParameters {
        writerLock.lock()
        let snapshot = latestWritten
        writerLock.unlock()
        return snapshot
    }

    /// Wait-free, lock-free snapshot read for the real-time audio thread.
    ///
    /// Returns `nil` only if a writer is concurrently mid-update; real-time callers should retain
    /// their previously cached parameters for the current callback and retry on the next callback.
    package func tryLoadRealtime() -> InputMonitorParameters? {
        Self.tryLoadRealtime(from: pointer)
    }

    /// Wait-free, lock-free, ARC-free snapshot read directly from the raw C11 atomic struct pointer.
    ///
    /// Intended for Core Audio IOProc render contexts that hold `pointer` directly while the owning
    /// session keeps `InputMonitorControlStore` alive until after `AudioDeviceStop` completes.
    static func tryLoadRealtime(
        from pointer: UnsafePointer<PhaslitAtomicInputMonitorControl>
    ) -> InputMonitorParameters? {
        var gain: Float = 0
        var routingMode: UInt32 = 0
        var primaryChannel: UInt32 = 0
        var secondaryChannel: UInt32 = 0
        var flags: UInt32 = 0

        guard
            phaslit_atomic_input_monitor_control_try_load(
                pointer,
                &gain,
                &routingMode,
                &primaryChannel,
                &secondaryChannel,
                &flags
            )
        else {
            return nil
        }

        let routing: InputMonitorChannelRouting
        if routingMode == UInt32(PHASLIT_INPUT_MONITOR_ROUTING_STEREO) {
            routing = .stereo(
                leftChannelIndex: Int(primaryChannel),
                rightChannelIndex: Int(secondaryChannel)
            )
        } else {
            routing = .mono(channelIndex: Int(primaryChannel))
        }

        let isMuted = (flags & UInt32(PHASLIT_INPUT_MONITOR_FLAG_MUTED)) != 0
        return InputMonitorParameters(
            gain: gain,
            channelRouting: routing,
            isMuted: isMuted
        )
    }

    private struct EncodedControl {
        let gain: Float
        let routingMode: UInt32
        let primaryChannel: UInt32
        let secondaryChannel: UInt32
        let flags: UInt32
    }

    private static func encode(_ parameters: InputMonitorParameters) -> EncodedControl {
        let routingMode: UInt32
        let primaryChannel: UInt32
        let secondaryChannel: UInt32

        switch parameters.channelRouting {
        case .mono(let channelIndex):
            let clamped = UInt32(max(0, channelIndex))
            routingMode = UInt32(PHASLIT_INPUT_MONITOR_ROUTING_MONO)
            primaryChannel = clamped
            secondaryChannel = clamped
        case .stereo(let leftChannelIndex, let rightChannelIndex):
            routingMode = UInt32(PHASLIT_INPUT_MONITOR_ROUTING_STEREO)
            primaryChannel = UInt32(max(0, leftChannelIndex))
            secondaryChannel = UInt32(max(0, rightChannelIndex))
        }

        let flags: UInt32 = parameters.isMuted ? UInt32(PHASLIT_INPUT_MONITOR_FLAG_MUTED) : 0
        return EncodedControl(
            gain: parameters.gain,
            routingMode: routingMode,
            primaryChannel: primaryChannel,
            secondaryChannel: secondaryChannel,
            flags: flags
        )
    }
}

/// Heap-allocated wait-free seqlock box bridging real-time IOProc input level measurements
/// (peak / RMS / clipping) to UI and control threads.
///
/// The render context holds only the raw `pointer`; the owning session keeps this box alive until
/// after `AudioDeviceStop` completes, avoiding any Swift ARC traffic on the audio thread.
package final class InputMonitorLevelBox: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<PhaslitAtomicInputMonitorLevel>

    package init() {
        pointer = UnsafeMutablePointer<PhaslitAtomicInputMonitorLevel>.allocate(capacity: 1)
        phaslit_atomic_input_monitor_level_init(pointer)
    }

    deinit {
        pointer.deallocate()
    }

    /// Publishes a new input level snapshot wait-free (safe to call on the real-time audio thread).
    package func store(_ snapshot: InputMonitorLevelSnapshot) {
        Self.storeRealtime(snapshot, into: pointer)
    }

    /// Resets the stored level snapshot back to silence.
    package func reset() {
        Self.storeRealtime(.silent, into: pointer)
    }

    /// Publishes an input level snapshot directly into the raw C11 atomic struct with zero ARC traffic.
    static func storeRealtime(
        _ snapshot: InputMonitorLevelSnapshot,
        into pointer: UnsafeMutablePointer<PhaslitAtomicInputMonitorLevel>
    ) {
        let clampedFrames = UInt32(min(max(0, snapshot.frameCount), Int(UInt32.max)))
        phaslit_atomic_input_monitor_level_store(
            pointer,
            snapshot.leftPeak,
            snapshot.rightPeak,
            snapshot.leftRMS,
            snapshot.rightRMS,
            snapshot.isClipping,
            clampedFrames
        )
    }

    /// Attempts to load a consistent input level snapshot without locking.
    ///
    /// Retries up to `maxAttempts` times if a concurrent real-time writer is mid-update.
    /// Returns `nil` only if all attempts collided with an active write.
    package func tryLoad(maxAttempts: Int = 4) -> InputMonitorLevelSnapshot? {
        let attempts = max(1, maxAttempts)
        for _ in 0..<attempts {
            var leftPeak: Float = 0
            var rightPeak: Float = 0
            var leftRMS: Float = 0
            var rightRMS: Float = 0
            var clipped = false
            var frameCount: UInt32 = 0

            if phaslit_atomic_input_monitor_level_try_load(
                pointer,
                &leftPeak,
                &rightPeak,
                &leftRMS,
                &rightRMS,
                &clipped,
                &frameCount
            ) {
                return InputMonitorLevelSnapshot(
                    leftPeak: leftPeak,
                    rightPeak: rightPeak,
                    leftRMS: leftRMS,
                    rightRMS: rightRMS,
                    isClipping: clipped,
                    frameCount: Int(frameCount)
                )
            }
        }
        return nil
    }
}
