import CPhaslitAtomics
import Foundation
import PhaslitDSP

/// Consistent snapshot of real-time pitch shift control parameters.
package struct PitchShiftControlSnapshot: Equatable, Sendable {
    package let transpose: PitchTranspose
    package let isBypassed: Bool
    package let resetGeneration: UInt64

    package init(
        transpose: PitchTranspose = .zero,
        isBypassed: Bool = true,
        resetGeneration: UInt64 = 0
    ) {
        self.transpose = transpose
        self.isBypassed = isBypassed
        self.resetGeneration = resetGeneration
    }
}

/// Real-time pitch shift latency and activation state reported by a live capture session.
package struct LivePitchShiftLatencyInfo: Equatable, Sendable {
    package static let inactive = LivePitchShiftLatencyInfo(
        isActive: false,
        configuredLatencySeconds: 0
    )

    package let isActive: Bool
    package let configuredLatencySeconds: TimeInterval

    package init(isActive: Bool, configuredLatencySeconds: TimeInterval) {
        self.isActive = isActive
        self.configuredLatencySeconds =
            (configuredLatencySeconds.isFinite && configuredLatencySeconds > 0)
            ? configuredLatencySeconds
            : 0
    }

    /// Additional lookahead latency introduced by the pitch-shift stage (`0` while bypassed).
    package var activeLatencySeconds: TimeInterval {
        isActive ? configuredLatencySeconds : 0
    }
}

/// Wait-free, lock-free bridge passing pitch transposition, bypass state, and reset requests
/// from UI / control threads to the real-time Core Audio IOProc thread.
///
/// Writers serialize using an internal non-real-time lock and publish a consistent snapshot
/// through a C11 atomic seqlock (`PhaslitAtomicPitchShiftControl`). Real-time callers invoke
/// `tryLoadRealtime()` or `tryLoadRealtime(from:)` using the raw C pointer with zero locks,
/// zero spins, zero heap allocations, and zero Swift ARC traffic.
package final class PitchShiftControlStore: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<PhaslitAtomicPitchShiftControl>
    private let writerLock = NSLock()
    private var latestWritten: PitchShiftControlSnapshot

    package init(initial: PitchTranspose = .zero, isBypassed: Bool = true) {
        let initialSnapshot = PitchShiftControlSnapshot(
            transpose: initial,
            isBypassed: isBypassed,
            resetGeneration: 0
        )
        self.latestWritten = initialSnapshot
        self.pointer = UnsafeMutablePointer<PhaslitAtomicPitchShiftControl>.allocate(capacity: 1)
        phaslit_atomic_pitch_shift_control_init(
            self.pointer,
            Int32(initialSnapshot.transpose.semitones),
            Self.encodeFlags(isBypassed: initialSnapshot.isBypassed),
            initialSnapshot.resetGeneration
        )
    }

    deinit {
        pointer.deallocate()
    }

    /// Most recently published pitch transposition value.
    package var transpose: PitchTranspose {
        load().transpose
    }

    /// Most recently published bypass state (`true` when pitch shifting is disabled).
    package var isBypassed: Bool {
        load().isBypassed
    }

    /// Returns the most recently published snapshot for UI / non-real-time inspection.
    package func load() -> PitchShiftControlSnapshot {
        writerLock.lock()
        let snapshot = latestWritten
        writerLock.unlock()
        return snapshot
    }

    /// Publishes a new transposition snapshot for the real-time audio thread while preserving
    /// the current bypass state (unless explicitly specified) and reset generation counter.
    package func store(_ transpose: PitchTranspose, isBypassed: Bool? = nil) {
        writerLock.lock()
        let next = PitchShiftControlSnapshot(
            transpose: transpose,
            isBypassed: isBypassed ?? latestWritten.isBypassed,
            resetGeneration: latestWritten.resetGeneration
        )
        latestWritten = next
        publishLocked(next)
        writerLock.unlock()
    }

    /// Updates the bypass flag while preserving the current semitone offset and reset generation.
    package func setBypassed(_ bypassed: Bool) {
        writerLock.lock()
        let next = PitchShiftControlSnapshot(
            transpose: latestWritten.transpose,
            isBypassed: bypassed,
            resetGeneration: latestWritten.resetGeneration
        )
        latestWritten = next
        publishLocked(next)
        writerLock.unlock()
    }

    /// Increments the reset generation counter so the real-time stage resets its internal AU state.
    @discardableResult
    package func requestReset() -> UInt64 {
        writerLock.lock()
        let nextGeneration = latestWritten.resetGeneration &+ 1
        let next = PitchShiftControlSnapshot(
            transpose: latestWritten.transpose,
            isBypassed: latestWritten.isBypassed,
            resetGeneration: nextGeneration
        )
        latestWritten = next
        publishLocked(next)
        writerLock.unlock()
        return nextGeneration
    }

    /// Wait-free, lock-free snapshot read for the real-time audio thread.
    ///
    /// Returns `nil` only if a writer is concurrently mid-update; real-time callers should retain
    /// their previously cached parameters for the current callback and retry on the next callback.
    package func tryLoadRealtime() -> PitchShiftControlSnapshot? {
        Self.tryLoadRealtime(from: pointer)
    }

    /// Wait-free, lock-free, ARC-free snapshot read directly from the raw C11 atomic struct pointer.
    ///
    /// Intended for Core Audio IOProc render contexts that hold `pointer` directly while the owning
    /// session keeps `PitchShiftControlStore` alive until after `AudioDeviceStop` completes.
    static func tryLoadRealtime(
        from pointer: UnsafePointer<PhaslitAtomicPitchShiftControl>
    ) -> PitchShiftControlSnapshot? {
        var semitones: Int32 = 0
        var flags: UInt32 = 0
        var resetGeneration: UInt64 = 0

        guard
            phaslit_atomic_pitch_shift_control_try_load(
                pointer,
                &semitones,
                &flags,
                &resetGeneration
            )
        else {
            return nil
        }

        let transpose = PitchTranspose(semitones: Int(semitones))
        let isBypassed = (flags & UInt32(PHASLIT_PITCH_SHIFT_FLAG_BYPASSED)) != 0
        return PitchShiftControlSnapshot(
            transpose: transpose,
            isBypassed: isBypassed,
            resetGeneration: resetGeneration
        )
    }

    private func publishLocked(_ snapshot: PitchShiftControlSnapshot) {
        phaslit_atomic_pitch_shift_control_store(
            pointer,
            Int32(snapshot.transpose.semitones),
            Self.encodeFlags(isBypassed: snapshot.isBypassed),
            snapshot.resetGeneration
        )
    }

    private static func encodeFlags(isBypassed: Bool) -> UInt32 {
        isBypassed ? UInt32(PHASLIT_PITCH_SHIFT_FLAG_BYPASSED) : 0
    }
}
