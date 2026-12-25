import CPhaslitAtomics
import Foundation
import PhaslitDSP

/// Real-time audio-thread-owned declick state used across live STFT pipeline transitions.
///
/// Stores only primitive value types so it executes on the Core Audio IOProc thread with zero
/// heap allocations, zero locks, and zero Swift ARC traffic. When switching from an active STFT
/// pipeline to a freshly initialized one (whose first `latencySamples` frames are silent), it
/// applies a short raised-cosine tail fade-out from the previous output sample followed by a
/// short raised-cosine fade-in once the new pipeline begins producing audio.
package struct LivePipelineDeclickState: Sendable {
    package static let defaultFadeOutDurationSeconds: Double = 0.002
    package static let defaultFadeInDurationSeconds: Double = 0.004
    package static let minimumFadeOutFrames: Int = 32
    package static let minimumFadeInFrames: Int = 64

    package let fadeOutLength: Int
    package let fadeInLength: Int

    private var activeFadeOutLength: Int = 0
    private var fadeOutIndex: Int = 0
    private var fadeOutStartLeft: Float = 0
    private var fadeOutStartRight: Float = 0

    private var fadeInDelayRemaining: Int = 0
    private var fadeInIndex: Int

    private var lastOutputLeft: Float = 0
    private var lastOutputRight: Float = 0

    package init(sampleRate: Double) {
        let validRate =
            (sampleRate.isFinite && sampleRate > 0)
            ? sampleRate
            : StereoSTFTPipeline.defaultSampleRate
        self.fadeOutLength = max(
            Self.minimumFadeOutFrames,
            Int((validRate * Self.defaultFadeOutDurationSeconds).rounded())
        )
        self.fadeInLength = max(
            Self.minimumFadeInFrames,
            Int((validRate * Self.defaultFadeInDurationSeconds).rounded())
        )
        self.fadeInIndex = self.fadeInLength
    }

    /// Arms a transition from the last rendered sample into a newly adopted pipeline.
    package mutating func beginTransition(newPipelineLatencySamples: Int) {
        let latency = max(0, newPipelineLatencySamples)
        fadeOutStartLeft = lastOutputLeft
        fadeOutStartRight = lastOutputRight
        if (fadeOutStartLeft != 0 || fadeOutStartRight != 0) && latency > 0 {
            activeFadeOutLength = min(fadeOutLength, latency)
            fadeOutIndex = 0
        } else {
            activeFadeOutLength = 0
            fadeOutIndex = 0
        }
        fadeInDelayRemaining = latency
        fadeInIndex = 0
    }

    /// Applies any active transition fade-out / fade-in in place and records the trailing sample.
    package mutating func apply(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else {
            return
        }

        let hasFadeOut = fadeOutIndex < activeFadeOutLength
        let hasFadeIn = fadeInIndex < fadeInLength
        if !hasFadeOut && !hasFadeIn {
            lastOutputLeft = left[frameCount - 1]
            lastOutputRight = right[frameCount - 1]
            return
        }

        var index = 0
        while index < frameCount {
            var sampleLeft = left[index]
            var sampleRight = right[index]

            if fadeInIndex < fadeInLength {
                if fadeInDelayRemaining > 0 {
                    // Suppress pre-latency circular-convolution ringing from the cold-started STFT pipeline.
                    sampleLeft = 0
                    sampleRight = 0
                    fadeInDelayRemaining -= 1
                } else {
                    let progress = (Float(fadeInIndex) + 0.5) / Float(fadeInLength)
                    let gain = 0.5 * (1.0 - cos(Float.pi * progress))
                    sampleLeft *= gain
                    sampleRight *= gain
                    fadeInIndex += 1
                }
            }

            if fadeOutIndex < activeFadeOutLength {
                let progress = (Float(fadeOutIndex) + 0.5) / Float(activeFadeOutLength)
                let tailGain = 0.5 * (1.0 + cos(Float.pi * progress))
                sampleLeft += fadeOutStartLeft * tailGain
                sampleRight += fadeOutStartRight * tailGain
                fadeOutIndex += 1
            }

            left[index] = sampleLeft
            right[index] = sampleRight
            index &+= 1
        }

        lastOutputLeft = left[frameCount - 1]
        lastOutputRight = right[frameCount - 1]
    }
}

/// Owns the C11 atomic pipeline swap slot and retired `StereoSTFTPipeline` lifetimes for a live session.
///
/// Control threads serialize publications under `lock`, publish new pipelines via release semantics,
/// and release retired pipelines strictly after the real-time audio thread acknowledges a newer
/// generation (or after `AudioDeviceStop` guarantees the IOProc can no longer run).
package final class LivePipelineSwapBox: @unchecked Sendable {
    package static let initialGeneration: UInt64 = 1

    package let slotPointer: UnsafeMutablePointer<PhaslitAtomicPipelineSlot>
    package let initialUnmanagedPipeline: Unmanaged<StereoSTFTPipeline>

    private let lock = NSLock()
    private var currentGenerationValue: UInt64
    private var currentPipeline: Unmanaged<StereoSTFTPipeline>?
    private var retiredPipelines: [(retiredAtGeneration: UInt64, pipeline: Unmanaged<StereoSTFTPipeline>)] = []
    private var isReleased = false

    package init(initialPipeline: StereoSTFTPipeline) {
        let retained = Unmanaged.passRetained(initialPipeline)
        let pointer = UnsafeMutablePointer<PhaslitAtomicPipelineSlot>.allocate(capacity: 1)
        phaslit_atomic_pipeline_slot_init(
            pointer,
            UInt(bitPattern: retained.toOpaque()),
            Self.initialGeneration
        )
        self.slotPointer = pointer
        self.initialUnmanagedPipeline = retained
        self.currentGenerationValue = Self.initialGeneration
        self.currentPipeline = retained
    }

    deinit {
        releaseAllAfterAudioStopped()
        slotPointer.deallocate()
    }

    package var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return currentGenerationValue
    }

    package var acknowledgedGeneration: UInt64 {
        phaslit_atomic_pipeline_slot_acknowledged_generation(slotPointer)
    }

    package var retiredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return retiredPipelines.count
    }

    /// Publishes `pipeline` for wait-free adoption on the next audio callback and reclaims
    /// any previously retired pipelines already acknowledged by the audio thread.
    @discardableResult
    package func publish(_ pipeline: StereoSTFTPipeline) -> UInt64 {
        lock.lock()
        guard !isReleased else {
            let gen = currentGenerationValue
            lock.unlock()
            return gen
        }

        let nextGeneration = currentGenerationValue &+ 1
        let retained = Unmanaged.passRetained(pipeline)
        let rawAddress = UInt(bitPattern: retained.toOpaque())
        if let previous = currentPipeline {
            retiredPipelines.append((retiredAtGeneration: nextGeneration, pipeline: previous))
        }
        currentPipeline = retained
        currentGenerationValue = nextGeneration
        phaslit_atomic_pipeline_slot_publish(slotPointer, rawAddress, nextGeneration)

        let toRelease = detachReclaimableLocked()
        lock.unlock()

        for unmanaged in toRelease {
            unmanaged.release()
        }
        return nextGeneration
    }

    /// Releases retired pipelines whose replacement generation has already been acknowledged
    /// by the real-time audio thread.
    @discardableResult
    package func reclaimRetired() -> Int {
        lock.lock()
        guard !isReleased, !retiredPipelines.isEmpty else {
            lock.unlock()
            return 0
        }
        let toRelease = detachReclaimableLocked()
        lock.unlock()

        for unmanaged in toRelease {
            unmanaged.release()
        }
        return toRelease.count
    }

    /// Releases the active and all retired pipelines. Must only be called once audio I/O is
    /// guaranteed to have stopped (e.g. after `AudioDeviceStop` returns) or in setup rollback.
    package func releaseAllAfterAudioStopped() {
        lock.lock()
        guard !isReleased else {
            lock.unlock()
            return
        }
        isReleased = true
        let active = currentPipeline
        let retired = retiredPipelines
        currentPipeline = nil
        retiredPipelines.removeAll()
        lock.unlock()

        active?.release()
        for entry in retired {
            entry.pipeline.release()
        }
    }

    /// Wait-free real-time poll invoked on the Core Audio IOProc thread before routing audio.
    ///
    /// Returns `true` when a newly published pipeline was adopted and acknowledged.
    @discardableResult
    @inline(__always)
    package static func pollSwap(
        slot: UnsafeMutablePointer<PhaslitAtomicPipelineSlot>,
        activePipeline: inout Unmanaged<StereoSTFTPipeline>,
        observedGeneration: inout UInt64,
        declickState: inout LivePipelineDeclickState
    ) -> Bool {
        var nextPointer: UInt = 0
        var nextGeneration: UInt64 = 0
        guard phaslit_atomic_pipeline_slot_try_load(slot, &nextPointer, &nextGeneration),
            nextGeneration != observedGeneration,
            let rawPointer = UnsafeMutableRawPointer(bitPattern: nextPointer)
        else {
            return false
        }

        let nextPipeline = Unmanaged<StereoSTFTPipeline>.fromOpaque(rawPointer)
        activePipeline = nextPipeline
        observedGeneration = nextGeneration
        phaslit_atomic_pipeline_slot_acknowledge(slot, nextGeneration)
        nextPipeline._withUnsafeGuaranteedRef { pipeline in
            declickState.beginTransition(newPipelineLatencySamples: pipeline.latencySamples)
        }
        return true
    }

    private func detachReclaimableLocked() -> [Unmanaged<StereoSTFTPipeline>] {
        let acknowledged = phaslit_atomic_pipeline_slot_acknowledged_generation(slotPointer)
        var toRelease: [Unmanaged<StereoSTFTPipeline>] = []
        var remaining: [(retiredAtGeneration: UInt64, pipeline: Unmanaged<StereoSTFTPipeline>)] = []
        remaining.reserveCapacity(retiredPipelines.count)

        for entry in retiredPipelines {
            if entry.retiredAtGeneration <= acknowledged {
                toRelease.append(entry.pipeline)
            } else {
                remaining.append(entry)
            }
        }
        retiredPipelines = remaining
        return toRelease
    }
}

/// Real-time audio-thread-owned mute/fade-out state used while keeping an old Process Tap alive
/// during an output-device reconfiguration handoff.
///
/// Stores only primitive value types so it executes on the Core Audio IOProc thread with zero
/// heap allocations, zero locks, and zero Swift ARC traffic.
package struct LiveHandoffMuteState: Sendable {
    package static let defaultFadeOutDurationSeconds: Double = 0.004
    package static let minimumFadeOutFrames: Int = 64

    package let fadeOutLength: Int
    package private(set) var isMuted: Bool = false
    private var fadeOutIndex: Int = 0
    private var fadeOutStartLeft: Float = 0
    private var fadeOutStartRight: Float = 0
    private var lastOutputLeft: Float = 0
    private var lastOutputRight: Float = 0

    package var isFullySilent: Bool {
        isMuted && fadeOutIndex >= fadeOutLength
    }

    internal var remainingFadeOutFrames: Int {
        max(0, fadeOutLength - fadeOutIndex)
    }

    package init(sampleRate: Double) {
        let validRate =
            (sampleRate.isFinite && sampleRate > 0)
            ? sampleRate
            : StereoSTFTPipeline.defaultSampleRate
        self.fadeOutLength = max(
            Self.minimumFadeOutFrames,
            Int((validRate * Self.defaultFadeOutDurationSeconds).rounded())
        )
    }

    /// Arms a one-way smooth raised-cosine fade-out to silence. Repeated calls are no-ops.
    package mutating func armMute() {
        guard !isMuted else {
            return
        }
        isMuted = true
        fadeOutStartLeft = lastOutputLeft
        fadeOutStartRight = lastOutputRight
        if fadeOutStartLeft != 0 || fadeOutStartRight != 0 {
            fadeOutIndex = 0
        } else {
            fadeOutIndex = fadeOutLength
        }
    }

    /// Tracks the trailing sample while unmuted, or writes a fade-out tail followed by exact zeros while muted.
    package mutating func apply(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else {
            return
        }
        guard isMuted else {
            lastOutputLeft = left[frameCount - 1]
            lastOutputRight = right[frameCount - 1]
            return
        }

        var index = 0
        while index < frameCount {
            if fadeOutIndex < fadeOutLength {
                let progress = (Float(fadeOutIndex) + 0.5) / Float(fadeOutLength)
                let gain = 0.5 * (1.0 + cos(Float.pi * progress))
                left[index] = fadeOutStartLeft * gain
                right[index] = fadeOutStartRight * gain
                fadeOutIndex += 1
            } else {
                left[index] = 0
                right[index] = 0
            }
            index &+= 1
        }

        lastOutputLeft = left[frameCount - 1]
        lastOutputRight = right[frameCount - 1]
    }
}

/// Heap-allocated wrapper owning C11 atomic flags signaling the IOProc to enter muted handoff mode
/// and confirming once the fade-out has completed and exact silence is being rendered.
internal final class AtomicHandoffMuteFlag: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<PhaslitAtomicGeneration>
    private let silentStorage: UnsafeMutablePointer<PhaslitAtomicGeneration>

    var pointer: UnsafePointer<PhaslitAtomicGeneration> {
        UnsafePointer(storage)
    }

    var silentMutablePointer: UnsafeMutablePointer<PhaslitAtomicGeneration> {
        silentStorage
    }

    var isSilent: Bool {
        phaslit_atomic_generation_load(silentStorage) != 0
    }

    init() {
        self.storage = UnsafeMutablePointer<PhaslitAtomicGeneration>.allocate(capacity: 1)
        self.silentStorage = UnsafeMutablePointer<PhaslitAtomicGeneration>.allocate(capacity: 1)
        phaslit_atomic_generation_init(self.storage)
        phaslit_atomic_generation_init(self.silentStorage)
    }

    deinit {
        storage.deallocate()
        silentStorage.deallocate()
    }

    func arm() {
        phaslit_atomic_generation_increment(storage)
    }
}
