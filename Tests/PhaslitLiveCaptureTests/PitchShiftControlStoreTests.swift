import CPhaslitAtomics
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

@Suite("PitchShiftControlStore Tests")
struct PitchShiftControlStoreTests {
    @Test("Initializes defaults, clamps semitones, and keeps bypass independent of 0 semitones")
    func initializationAndIndependentBypass() {
        let defaultStore = PitchShiftControlStore()
        #expect(defaultStore.transpose == .zero)
        #expect(defaultStore.isBypassed == true)
        #expect(
            defaultStore.load() == PitchShiftControlSnapshot(transpose: .zero, isBypassed: true, resetGeneration: 0))
        #expect(
            defaultStore.tryLoadRealtime()
                == PitchShiftControlSnapshot(transpose: .zero, isBypassed: true, resetGeneration: 0))

        // Bypass defaults to true even with non-zero semitones unless explicitly enabled.
        let preservedBypassed = PitchShiftControlStore(initial: PitchTranspose(semitones: 5))
        #expect(preservedBypassed.transpose == PitchTranspose(semitones: 5))
        #expect(preservedBypassed.isBypassed == true)
        #expect(preservedBypassed.load().isBypassed == true)

        let activeStore = PitchShiftControlStore(initial: PitchTranspose(semitones: 5), isBypassed: false)
        #expect(activeStore.transpose == PitchTranspose(semitones: 5))
        #expect(activeStore.isBypassed == false)
        #expect(activeStore.load().isBypassed == false)

        // 0 semitones stays active (non-bypassed) when isBypassed: false is passed.
        let zeroActive = PitchShiftControlStore(initial: .zero, isBypassed: false)
        #expect(zeroActive.transpose == .zero)
        #expect(zeroActive.isBypassed == false)
        #expect(zeroActive.load().isBypassed == false)

        let clamped = PitchTranspose(semitones: 99)
        #expect(clamped.semitones == PitchTranspose.maxSemitones)
    }

    @Test("Round-trips store, setBypassed, and requestReset via wrapper and raw C pointer API")
    func roundTripMutationsAndRawPointer() {
        let store = PitchShiftControlStore()

        // Storing semitones without isBypassed preserves the current bypassed state (true).
        store.store(PitchTranspose(semitones: 3))
        let snap1 = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: 3), isBypassed: true, resetGeneration: 0)
        #expect(store.load() == snap1)
        #expect(store.tryLoadRealtime() == snap1)
        #expect(PitchShiftControlStore.tryLoadRealtime(from: UnsafePointer(store.pointer)) == snap1)

        // Enabling preserves stored semitones.
        store.setBypassed(false)
        let snap2 = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: 3), isBypassed: false, resetGeneration: 0)
        #expect(store.load() == snap2)
        #expect(PitchShiftControlStore.tryLoadRealtime(from: UnsafePointer(store.pointer)) == snap2)

        let gen1 = store.requestReset()
        #expect(gen1 == 1)
        let snap3 = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: 3), isBypassed: false, resetGeneration: 1)
        #expect(store.load() == snap3)
        #expect(PitchShiftControlStore.tryLoadRealtime(from: UnsafePointer(store.pointer)) == snap3)

        // Storing 0 semitones preserves both resetGeneration and active (non-bypassed) state.
        store.store(.zero)
        let snap4 = PitchShiftControlSnapshot(transpose: .zero, isBypassed: false, resetGeneration: 1)
        #expect(store.load() == snap4)
        #expect(PitchShiftControlStore.tryLoadRealtime(from: UnsafePointer(store.pointer)) == snap4)

        // Explicit isBypassed in store(_:isBypassed:) updates both fields atomically.
        store.store(PitchTranspose(semitones: -2), isBypassed: true)
        let snap5 = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: -2), isBypassed: true, resetGeneration: 1)
        #expect(store.load() == snap5)
    }

    @Test("Concurrent reads and writes never produce torn snapshots")
    func concurrentAccessNeverTears() async {
        let store = PitchShiftControlStore(initial: PitchTranspose(semitones: -5), isBypassed: false)
        let profileA = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: -5), isBypassed: false, resetGeneration: 0)
        let profileB = PitchShiftControlSnapshot(
            transpose: PitchTranspose(semitones: 7), isBypassed: false, resetGeneration: 0)
        let iterations = 40_000

        let writer = Task.detached(priority: .userInitiated) {
            for index in 0..<iterations {
                store.store(index.isMultiple(of: 2) ? profileA.transpose : profileB.transpose)
            }
            store.store(profileB.transpose)
        }

        let reader = Task.detached(priority: .high) { () -> (reads: Int, tornCount: Int) in
            var reads = 0
            var tornCount = 0
            for _ in 0..<(iterations * 2) {
                if let snapshot = store.tryLoadRealtime() {
                    reads += 1
                    if snapshot != profileA && snapshot != profileB {
                        tornCount += 1
                    }
                }
            }
            return (reads, tornCount)
        }

        await writer.value
        let result = await reader.value

        #expect(result.reads > 0)
        #expect(result.tornCount == 0)
        #expect(store.tryLoadRealtime() == profileB)
    }

    @Test("C seqlock try_load returns false without modifying outputs while sequence is odd")
    func cSeqlockReturnsFalseDuringInProgressWrite() {
        var control = PhaslitAtomicPitchShiftControl()
        phaslit_atomic_pitch_shift_control_init(&control, 4, 0, 2)

        // Simulate an in-progress write by setting an odd sequence number directly via store-like state.
        var semitonesOut: Int32 = 99
        var flagsOut: UInt32 = 123
        var generationOut: UInt64 = 456

        // Even sequence succeeds first.
        let initialLoaded = phaslit_atomic_pitch_shift_control_try_load(
            &control,
            &semitonesOut,
            &flagsOut,
            &generationOut
        )
        #expect(initialLoaded == true)
        #expect(semitonesOut == 4)
        #expect(flagsOut == 0)
        #expect(generationOut == 2)

        // Force odd sequence number (write in progress).
        withUnsafeMutableBytes(of: &control) { rawBytes in
            rawBytes.storeBytes(of: UInt64(1), as: UInt64.self)
        }
        semitonesOut = 99
        flagsOut = 123
        generationOut = 456

        let duringWrite = phaslit_atomic_pitch_shift_control_try_load(
            &control,
            &semitonesOut,
            &flagsOut,
            &generationOut
        )
        #expect(duringWrite == false)
        #expect(semitonesOut == 99)
        #expect(flagsOut == 123)
        #expect(generationOut == 456)
    }
}
