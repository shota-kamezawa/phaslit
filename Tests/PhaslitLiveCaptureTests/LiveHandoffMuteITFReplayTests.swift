import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitConcurrencyTestSupport
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitITFTestSupport
import Testing

@testable import PhaslitLiveCapture

/// Engine lifecycle states defined by `specs/quint/LiveHandoffMute.qnt`.
private enum LiveHandoffMuteEngineState: String, Equatable, Sendable {
    case stopped
    case running
    case reconfiguring
}

/// Reconfiguration reasons defined by `specs/quint/LiveHandoffMute.qnt`.
private enum LiveHandoffMuteReconfigReason: String, Equatable, Sendable {
    case none
    case `switch`
    case disconnect
}

/// Background worker phases defined by `specs/quint/LiveHandoffMute.qnt`.
private enum LiveHandoffMuteWorkerPhase: String, Equatable, Sendable {
    case idle
    case handoffWaiting
    case readyToTeardown
    case startingSession
}

/// Deferred control-thread caller states defined by `specs/quint/LiveHandoffMute.qnt`.
private enum LiveHandoffMuteCallerOp: String, Equatable, Sendable {
    case idle
    case stopping
    case startingA
    case startingB
}

/// Muted-handoff wait exit reasons defined by `specs/quint/LiveHandoffMute.qnt`.
private enum LiveHandoffMuteWaitExitReason: String, Equatable, Sendable {
    case none
    case silent
    case timeout
    case cancelled
}

/// Decoded model state corresponding to all 32 variables of `specs/quint/LiveHandoffMute.qnt`.
private struct LiveHandoffMuteModelState: Equatable, Sendable {
    let stateIndex: Int
    let engineState: LiveHandoffMuteEngineState
    let isDeinitialized: Bool
    let sessionGen: Int
    let activeSource: Int
    let reconfigReason: LiveHandoffMuteReconfigReason
    let reconfigAttempt: Int
    let engineTap: Int
    let engineAggAlive: Bool
    let retainedTap: Int
    let workerPhase: LiveHandoffMuteWorkerPhase
    let workerGen: Int
    let workerSource: Int
    let workerAttempt: Int
    let workerTap: Int
    let workerAggAlive: Bool
    let callerOp: LiveHandoffMuteCallerOp
    let lastOutputNonZero: Bool
    let muteFlagArmed: Bool
    let muteStateMuted: Bool
    let fadeRemaining: Int
    let muteSilentFlag: Bool
    let waitExitReason: LiveHandoffMuteWaitExitReason
    let nextTapId: Int
    let aliveTaps: Set<Int>
    let destroyedTaps: Set<Int>
    let tapHandleValid: [Int: Bool]
    let tapReuseFallbackLost: Bool
    let disconnectTap: Int
    let disconnectGen: Int
    let disconnectAggAlive: Bool
    let prematureAggregateDestroy: Bool
    let doubleDestroyedTap: Bool
    let actionTaken: String?

    init(from state: ITFState, traceName: String) throws {
        self.stateIndex = state.index
        self.engineState = try Self.parseEnum(
            state.stringValue(forVariable: "engineState", traceName: traceName),
            variable: "engineState",
            stateIndex: state.index,
            traceName: traceName
        )
        self.isDeinitialized = try state.boolValue(forVariable: "isDeinitialized", traceName: traceName)
        self.sessionGen = try state.intValue(forVariable: "sessionGen", traceName: traceName)
        self.activeSource = try state.intValue(forVariable: "activeSource", traceName: traceName)
        self.reconfigReason = try Self.parseEnum(
            state.stringValue(forVariable: "reconfigReason", traceName: traceName),
            variable: "reconfigReason",
            stateIndex: state.index,
            traceName: traceName
        )
        self.reconfigAttempt = try state.intValue(forVariable: "reconfigAttempt", traceName: traceName)
        self.engineTap = try state.intValue(forVariable: "engineTap", traceName: traceName)
        self.engineAggAlive = try state.boolValue(forVariable: "engineAggAlive", traceName: traceName)
        self.retainedTap = try state.intValue(forVariable: "retainedTap", traceName: traceName)
        self.workerPhase = try Self.parseEnum(
            state.stringValue(forVariable: "workerPhase", traceName: traceName),
            variable: "workerPhase",
            stateIndex: state.index,
            traceName: traceName
        )
        self.workerGen = try state.intValue(forVariable: "workerGen", traceName: traceName)
        self.workerSource = try state.intValue(forVariable: "workerSource", traceName: traceName)
        self.workerAttempt = try state.intValue(forVariable: "workerAttempt", traceName: traceName)
        self.workerTap = try state.intValue(forVariable: "workerTap", traceName: traceName)
        self.workerAggAlive = try state.boolValue(forVariable: "workerAggAlive", traceName: traceName)
        self.callerOp = try Self.parseEnum(
            state.stringValue(forVariable: "callerOp", traceName: traceName),
            variable: "callerOp",
            stateIndex: state.index,
            traceName: traceName
        )
        self.lastOutputNonZero = try state.boolValue(forVariable: "lastOutputNonZero", traceName: traceName)
        self.muteFlagArmed = try state.boolValue(forVariable: "muteFlagArmed", traceName: traceName)
        self.muteStateMuted = try state.boolValue(forVariable: "muteStateMuted", traceName: traceName)
        self.fadeRemaining = try state.intValue(forVariable: "fadeRemaining", traceName: traceName)
        self.muteSilentFlag = try state.boolValue(forVariable: "muteSilentFlag", traceName: traceName)
        self.waitExitReason = try Self.parseEnum(
            state.stringValue(forVariable: "waitExitReason", traceName: traceName),
            variable: "waitExitReason",
            stateIndex: state.index,
            traceName: traceName
        )
        self.nextTapId = try state.intValue(forVariable: "nextTapId", traceName: traceName)
        self.aliveTaps = try state.intSetValue(forVariable: "aliveTaps", traceName: traceName)
        self.destroyedTaps = try state.intSetValue(forVariable: "destroyedTaps", traceName: traceName)
        self.tapHandleValid = try state.intBoolMapValue(forVariable: "tapHandleValid", traceName: traceName)
        self.tapReuseFallbackLost = try state.boolValue(forVariable: "tapReuseFallbackLost", traceName: traceName)
        self.disconnectTap = try state.intValue(forVariable: "disconnectTap", traceName: traceName)
        self.disconnectGen = try state.intValue(forVariable: "disconnectGen", traceName: traceName)
        self.disconnectAggAlive = try state.boolValue(forVariable: "disconnectAggAlive", traceName: traceName)
        self.prematureAggregateDestroy = try state.boolValue(
            forVariable: "prematureAggregateDestroy", traceName: traceName)
        self.doubleDestroyedTap = try state.boolValue(forVariable: "doubleDestroyedTap", traceName: traceName)
        self.actionTaken = state.actionTaken
    }

    var hasInFlightSessionOp: Bool {
        workerPhase != .idle || disconnectAggAlive
    }

    private static func parseEnum<T: RawRepresentable>(
        _ raw: String,
        variable: String,
        stateIndex: Int,
        traceName: String
    ) throws -> T where T.RawValue == String {
        guard let parsed = T(rawValue: raw) else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: stateIndex,
                variable: variable,
                expected: "\(T.self)",
                actual: raw
            )
        }
        return parsed
    }
}

/// Actions defined by `LiveHandoffMuteBase.step`.
private enum LiveHandoffMuteAction: String, Hashable, Sendable {
    case `init`
    case startSourceA
    case startSourceB
    case startSessionFailure
    case stopEngine
    case beginStartSourceA
    case beginStartSourceB
    case beginStopEngine
    case finishStopEngine
    case finishStartSessionSuccess
    case finishStartSessionFailure
    case deinitEngine
    case scheduleOutputSwitch
    case beginOutputDisconnect
    case finishOutputDisconnect
    case workerBeginHandoffNonZero
    case workerBeginHandoffSilentStream
    case workerBeginFromRetainedTap
    case ioProcTick
    case workerWaitExitSilent
    case workerWaitExitTimeout
    case workerWaitExitCancelled
    case workerTeardownAndDetach
    case workerStartReuseSuccess
    case workerStartFallbackFreshSuccess
    case workerStartRetryableFailure
    case workerStartFallbackFreshFailure
    case workerStartFallbackFreshRetryableFailure
    case workerStartFinalFailure

    static let fullMBTCoverage: Set<LiveHandoffMuteAction> = [
        .startSourceA,
        .startSourceB,
        .startSessionFailure,
        .stopEngine,
        .beginStartSourceA,
        .beginStartSourceB,
        .beginStopEngine,
        .finishStopEngine,
        .finishStartSessionSuccess,
        .finishStartSessionFailure,
        .deinitEngine,
        .scheduleOutputSwitch,
        .beginOutputDisconnect,
        .finishOutputDisconnect,
        .workerBeginHandoffNonZero,
        .workerBeginHandoffSilentStream,
        .workerBeginFromRetainedTap,
        .ioProcTick,
        .workerWaitExitSilent,
        .workerWaitExitTimeout,
        .workerWaitExitCancelled,
        .workerTeardownAndDetach,
        .workerStartReuseSuccess,
        .workerStartFallbackFreshSuccess,
        .workerStartRetryableFailure,
        .workerStartFallbackFreshFailure,
        .workerStartFallbackFreshRetryableFailure,
        .workerStartFinalFailure,
    ]
}

// MARK: - Deterministic Replay Harness

private enum ReplayThreadRole: Sendable {
    case worker
    case disconnect
    case deferredCaller
}

/// Thread-safe one-shot barrier allowing a test driver to pause and step a background thread.
private final class ReplayGate: @unchecked Sendable {
    private let condition = NSCondition()
    private let name: String
    private var isOpen = false
    private var isShuttingDown = false
    private var waitingCount = 0
    private var arrivalSequence = 0

    init(name: String) {
        self.name = name
    }

    func awaitPass() {
        condition.lock()
        waitingCount += 1
        arrivalSequence += 1
        condition.broadcast()
        while !isOpen && !isShuttingDown {
            condition.wait()
        }
        waitingCount -= 1
        if isOpen {
            isOpen = false
        }
        condition.unlock()
    }

    func waitForArrival(since priorSequence: Int, timeout: TimeInterval = 5.0, traceName: String, stateIndex: Int)
        throws
    {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while arrivalSequence <= priorSequence && !isShuttingDown {
            if !condition.wait(until: deadline) {
                throw ITFReplayError.stateMismatch(
                    traceName: traceName,
                    stateIndex: stateIndex,
                    action: name,
                    field: "gate.arrival",
                    expected: "arrivalSequence > \(priorSequence)",
                    actual: "timeout (arrivalSequence=\(arrivalSequence), waiting=\(waitingCount))"
                )
            }
        }
    }

    var currentArrivalSequence: Int {
        condition.lock()
        defer { condition.unlock() }
        return arrivalSequence
    }

    func openOnce() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    func shutdown() {
        condition.lock()
        isShuttingDown = true
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Tracks completion counts for asynchronous replay threads.
private final class ReplayCheckpoint: @unchecked Sendable {
    private let condition = NSCondition()
    private let name: String
    private var count = 0
    private var isShuttingDown = false

    init(name: String) {
        self.name = name
    }

    var currentCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return count
    }

    func signal() {
        condition.lock()
        count += 1
        condition.broadcast()
        condition.unlock()
    }

    func wait(since priorCount: Int, timeout: TimeInterval = 5.0, traceName: String, stateIndex: Int) throws {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while count <= priorCount && !isShuttingDown {
            if !condition.wait(until: deadline) {
                throw ITFReplayError.stateMismatch(
                    traceName: traceName,
                    stateIndex: stateIndex,
                    action: name,
                    field: "checkpoint.signal",
                    expected: "count > \(priorCount)",
                    actual: "timeout (count=\(count))"
                )
            }
        }
    }

    func shutdown() {
        condition.lock()
        isShuttingDown = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Thread-safe mock session monitor factory capturing the active session monitor.
private final class ReplayMonitorFactory: AudioSessionMonitorFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _monitors: [ReplaySessionMonitor] = []

    var latestMonitor: ReplaySessionMonitor? {
        lock.lock()
        defer { lock.unlock() }
        return _monitors.last
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        let monitor = ReplaySessionMonitor(onEvent: onEvent)
        lock.lock()
        _monitors.append(monitor)
        lock.unlock()
        return monitor
    }

    func startMonitoring(
        source: AudioCaptureSource,
        outputDevice: AudioOutputDevice,
        followDefaultOutputDevice: Bool,
        onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void
    ) -> any AudioSessionMonitoring {
        startMonitoring(source: source, outputDevice: outputDevice, onEvent: onEvent)
    }
}

private final class ReplaySessionMonitor: AudioSessionMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (AudioSessionMonitorEvent) -> Void
    private var isStopped = false

    init(onEvent: @escaping @Sendable (AudioSessionMonitorEvent) -> Void) {
        self.onEvent = onEvent
    }

    func stop() {
        lock.lock()
        isStopped = true
        lock.unlock()
    }

    func emit(_ event: AudioSessionMonitorEvent) {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        guard !stopped else { return }
        onEvent(event)
    }
}

private struct FaultPlan: Sendable {
    var failDefaultOutputWithUnavailable = false
    var defaultOutputError: AudioCaptureError?
    var failFirstAggregateCreate = false
    var createTapError: AudioCaptureError?
}

/// Controllable Core Audio HAL double tracking exact Tap/Aggregate lifetimes and coordinating gates.
private final class LiveHandoffMuteMockHAL: @unchecked Sendable {
    static let sampleRate: Double = 48_000
    static let fadeStepFrames: Int = 96
    static let primeFrames: Int = 640
    static let outputDeviceID: AudioDeviceID = 100
    static let selfProcessObjectID: AudioObjectID = 900
    static let sourceBProcess = AudioProcess(
        id: 502,
        pid: 5_002,
        bundleID: "com.example.sourceb",
        name: "SourceB",
        isRunning: true,
        isRunningOutput: true
    )

    private let lock = NSLock()
    private var threadRoles: [ObjectIdentifier: ReplayThreadRole] = [:]
    private var isShuttingDown = false

    private var _nextTapID: AudioObjectID = 1
    private var _aliveTaps: Set<Int> = []
    private var _destroyedTaps: Set<Int> = []
    private var _doubleDestroyedTap = false

    private var _nextAggregateID: AudioDeviceID = 300
    private var _aliveAggregates: Set<AudioDeviceID> = []
    private var _maxConcurrentAggregates = 0
    private var _activeIOProc: AudioDeviceIOProc?
    private var _activeClientData: UnsafeMutableRawPointer?
    private var _activeAggregateID: AudioDeviceID = kAudioObjectUnknown
    private var _prematureAggregateDestroy = false
    private var _handoffActiveForDestroyCheck = false
    private var _handoffWaitExitedForDestroyCheck = false
    private var _pauseWorkerOnStopDevice = false

    private var _virtualNow = Date(timeIntervalSince1970: 1_000)
    private var _faultPlans: [String: FaultPlan] = [:]
    private var _pendingWorkItems: [DispatchWorkItem] = []

    let workerHandoffWaitGate = ReplayGate(name: "workerHandoffWait")
    let workerStopDeviceGate = ReplayGate(name: "workerStopDevice")
    let workerStartSessionGate = ReplayGate(name: "workerStartSession")
    let disconnectStopDeviceGate = ReplayGate(name: "disconnectStopDevice")
    let callerStartSessionGate = ReplayGate(name: "callerStartSession")

    let workerCompleted = ReplayCheckpoint(name: "workerCompleted")
    let disconnectCompleted = ReplayCheckpoint(name: "disconnectCompleted")
    let callerWaiting = ReplayCheckpoint(name: "callerWaiting")
    let callerCompleted = ReplayCheckpoint(name: "callerCompleted")

    private var _lastCallerError: (any Error)?

    let outputDevice = AudioOutputDevice(
        id: outputDeviceID,
        uid: "MockOutputUID",
        name: "Mock Output",
        outputChannelCount: 2,
        sampleRate: sampleRate,
        isDefault: true
    )

    private static let float32StereoASBD = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    func setThreadRole(_ role: ReplayThreadRole?) {
        let key = ObjectIdentifier(Thread.current)
        lock.lock()
        if let role {
            threadRoles[key] = role
        } else {
            threadRoles.removeValue(forKey: key)
        }
        lock.unlock()
    }

    private func currentRole() -> ReplayThreadRole? {
        let key = ObjectIdentifier(Thread.current)
        lock.lock()
        defer { lock.unlock() }
        return threadRoles[key]
    }

    private func roleKey(_ role: ReplayThreadRole?) -> String {
        switch role {
        case .worker: return "worker"
        case .disconnect: return "disconnect"
        case .deferredCaller: return "deferredCaller"
        case nil: return "main"
        }
    }

    func setFaultPlan(_ plan: FaultPlan, for role: ReplayThreadRole?) {
        lock.lock()
        _faultPlans[roleKey(role)] = plan
        lock.unlock()
    }

    func clearFaultPlan(for role: ReplayThreadRole?) {
        lock.lock()
        _faultPlans.removeValue(forKey: roleKey(role))
        lock.unlock()
    }

    func enqueueWorkItem(_ workItem: DispatchWorkItem) {
        lock.lock()
        _pendingWorkItems.append(workItem)
        lock.unlock()
    }

    func hasActiveWorkItem() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pendingWorkItems.contains { !$0.isCancelled }
    }

    func performActiveWorkItem() -> Bool {
        lock.lock()
        var selected: DispatchWorkItem?
        while let last = _pendingWorkItems.popLast() {
            if !last.isCancelled {
                _pendingWorkItems.removeAll()
                selected = last
                break
            }
        }
        lock.unlock()
        guard let selected else {
            return false
        }
        selected.perform()
        return true
    }

    func advanceClock(by seconds: TimeInterval) {
        lock.lock()
        _virtualNow = _virtualNow.addingTimeInterval(seconds)
        lock.unlock()
    }

    func resetClock() {
        lock.lock()
        _virtualNow = Date(timeIntervalSince1970: 1_000)
        lock.unlock()
    }

    func setHandoffDestroyTracking(active: Bool, waitExited: Bool) {
        lock.lock()
        _handoffActiveForDestroyCheck = active
        _handoffWaitExitedForDestroyCheck = waitExited
        lock.unlock()
    }

    func setPauseWorkerOnStopDevice(_ pause: Bool) {
        lock.lock()
        _pauseWorkerOnStopDevice = pause
        lock.unlock()
    }

    func setLastCallerError(_ error: (any Error)?) {
        lock.lock()
        _lastCallerError = error
        lock.unlock()
    }

    func takeLastCallerError() -> (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        let error = _lastCallerError
        _lastCallerError = nil
        return error
    }

    func beginShutdown() {
        lock.lock()
        isShuttingDown = true
        lock.unlock()
        workerHandoffWaitGate.shutdown()
        workerStopDeviceGate.shutdown()
        workerStartSessionGate.shutdown()
        disconnectStopDeviceGate.shutdown()
        callerStartSessionGate.shutdown()
        workerCompleted.shutdown()
        disconnectCompleted.shutdown()
        callerWaiting.shutdown()
        callerCompleted.shutdown()
    }

    struct Snapshot {
        let nextTapID: Int
        let aliveTaps: Set<Int>
        let destroyedTaps: Set<Int>
        let doubleDestroyedTap: Bool
        let aliveAggregateCount: Int
        let maxConcurrentAggregates: Int
        let prematureAggregateDestroy: Bool
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            nextTapID: Int(_nextTapID),
            aliveTaps: _aliveTaps,
            destroyedTaps: _destroyedTaps,
            doubleDestroyedTap: _doubleDestroyedTap,
            aliveAggregateCount: _aliveAggregates.count,
            maxConcurrentAggregates: _maxConcurrentAggregates,
            prematureAggregateDestroy: _prematureAggregateDestroy
        )
    }

    func activeRenderHandle() -> (AudioDeviceIOProc, UnsafeMutableRawPointer)? {
        lock.lock()
        defer { lock.unlock() }
        guard let proc = _activeIOProc, let clientData = _activeClientData else {
            return nil
        }
        return (proc, clientData)
    }

    func renderMuteStateSnapshot() -> (
        armed: Bool, muted: Bool, remainingFadeFrames: Int, silentFlag: Bool
    )? {
        lock.lock()
        defer { lock.unlock() }
        guard let clientData = _activeClientData else {
            return nil
        }
        let context = clientData.assumingMemoryBound(to: PassthroughRenderContext.self)
        let armed = phaslit_atomic_generation_load(context.pointee.handoffMuteFlag) != 0
        let muted = context.pointee.handoffMuteState.isMuted
        let remaining = context.pointee.handoffMuteState.remainingFadeOutFrames
        let silentFlag = phaslit_atomic_generation_load(context.pointee.handoffMuteSilentFlag) != 0
        return (armed, muted, remaining, silentFlag)
    }

    @discardableResult
    func invokeIOProc(frameCount: Int, sampleValue: Float) -> [[Float]] {
        guard let (proc, clientData) = activeRenderHandle() else {
            return []
        }
        let inputSamples = [Float](repeating: sampleValue, count: frameCount * 2)
        let outputSamples = [Float](repeating: 0, count: frameCount * 2)
        var now = AudioTimeStamp()
        var inTime = AudioTimeStamp()
        var outTime = AudioTimeStamp()
        var captured: [[Float]] = []
        withMockAudioBufferList(buffers: [(2, inputSamples)]) { inList in
            withMockMutableAudioBufferList(buffers: [(2, outputSamples)]) { outList, readOutputs in
                _ = proc(Self.outputDeviceID, &now, inList, &inTime, outList, &outTime, clientData)
                captured = readOutputs()
            }
        }
        return captured
    }

    var hal: CoreAudioPassthroughHAL {
        CoreAudioPassthroughHAL(
            outputDevices: { [self] in [outputDevice] },
            defaultOutputDevice: { [self] in
                let role = currentRole()
                if role == .worker {
                    workerStartSessionGate.awaitPass()
                } else if role == .deferredCaller {
                    callerStartSessionGate.awaitPass()
                }
                lock.lock()
                let key = roleKey(role)
                let error = _faultPlans[key]?.defaultOutputError
                if error != nil {
                    _faultPlans[key]?.defaultOutputError = nil
                }
                lock.unlock()
                if let error {
                    throw error
                }
                return outputDevice
            },
            isDeviceAlive: { [self] _ in
                let role = currentRole()
                lock.lock()
                let key = roleKey(role)
                let shouldFail = _faultPlans[key]?.failDefaultOutputWithUnavailable ?? false
                lock.unlock()
                return !shouldFail
            },
            streamConfigurationChannelCounts: { _, scope in
                scope == kAudioDevicePropertyScopeInput ? [2] : [2]
            },
            translatePIDToProcessObject: { _ in Self.selfProcessObjectID },
            processObjectList: { [Self.selfProcessObjectID, Self.sourceBProcess.id] },
            processPID: { objectID in
                if objectID == Self.selfProcessObjectID {
                    return ProcessInfo.processInfo.processIdentifier
                }
                if objectID == Self.sourceBProcess.id {
                    return Self.sourceBProcess.pid
                }
                return nil
            },
            createProcessTap: { [self] _ in
                let role = currentRole()
                lock.lock()
                defer { lock.unlock() }
                let key = roleKey(role)
                if let err = _faultPlans[key]?.createTapError {
                    _faultPlans[key]?.createTapError = nil
                    switch err {
                    case .permissionDenied(let status):
                        return (status ?? OSStatus(kAudioHardwareIllegalOperationError), kAudioObjectUnknown)
                    case .tapCreationFailed(let status):
                        return (status, kAudioObjectUnknown)
                    default:
                        return (OSStatus(-1), kAudioObjectUnknown)
                    }
                }
                let tapID = _nextTapID
                _nextTapID += 1
                _aliveTaps.insert(Int(tapID))
                return (noErr, tapID)
            },
            destroyProcessTap: { [self] tapID in
                lock.lock()
                defer { lock.unlock() }
                let id = Int(tapID)
                if !_aliveTaps.contains(id) || _destroyedTaps.contains(id) {
                    _doubleDestroyedTap = true
                }
                _aliveTaps.remove(id)
                _destroyedTaps.insert(id)
                return noErr
            },
            tapUID: { tapID in "mock-tap-uid-\(tapID)" },
            tapFormat: { _ in Self.float32StereoASBD },
            createAggregateDevice: { [self] _ in
                let role = currentRole()
                lock.lock()
                defer { lock.unlock() }
                let key = roleKey(role)
                if _faultPlans[key]?.failFirstAggregateCreate == true {
                    _faultPlans[key]?.failFirstAggregateCreate = false
                    return (OSStatus(-10851), kAudioObjectUnknown)
                }
                let aggID = _nextAggregateID
                _nextAggregateID += 1
                _aliveAggregates.insert(aggID)
                if _aliveAggregates.count > _maxConcurrentAggregates {
                    _maxConcurrentAggregates = _aliveAggregates.count
                }
                return (noErr, aggID)
            },
            destroyAggregateDevice: { [self] deviceID in
                lock.lock()
                defer { lock.unlock() }
                if _handoffActiveForDestroyCheck && !_handoffWaitExitedForDestroyCheck {
                    if let clientData = _activeClientData {
                        let context = clientData.assumingMemoryBound(to: PassthroughRenderContext.self)
                        let silent = phaslit_atomic_generation_load(context.pointee.handoffMuteSilentFlag) != 0
                        if !silent {
                            _prematureAggregateDestroy = true
                        }
                    }
                }
                _aliveAggregates.remove(deviceID)
                if _activeAggregateID == deviceID {
                    _activeIOProc = nil
                    _activeClientData = nil
                    _activeAggregateID = kAudioObjectUnknown
                }
                return noErr
            },
            streamIDs: { _, scope in
                scope == kAudioDevicePropertyScopeOutput ? [401] : [402]
            },
            streamVirtualFormat: { _ in Self.float32StereoASBD },
            deviceStreamFormat: { _, _ in Self.float32StereoASBD },
            deviceLatencyInfo: { _, fallbackSampleRate in
                CoreAudioDeviceLatencyInfo(
                    sampleRate: fallbackSampleRate,
                    bufferFrameSize: 256,
                    outputDeviceLatency: 64,
                    outputSafetyOffset: 32,
                    outputStreamLatency: 16
                )
            },
            createIOProcID: { [self] deviceID, ioProc, clientData in
                lock.lock()
                _activeAggregateID = deviceID
                _activeIOProc = ioProc
                _activeClientData = clientData
                lock.unlock()
                return (noErr, ioProc)
            },
            destroyIOProcID: { _, _ in noErr },
            startDevice: { _, _ in noErr },
            stopDevice: { [self] _, _ in
                let role = currentRole()
                if role == .worker {
                    lock.lock()
                    let shouldPause = _pauseWorkerOnStopDevice
                    lock.unlock()
                    if shouldPause {
                        workerStopDeviceGate.awaitPass()
                    }
                } else if role == .disconnect {
                    disconnectStopDeviceGate.awaitPass()
                }
                return noErr
            },
            currentDate: { [self] in
                lock.lock()
                defer { lock.unlock() }
                return _virtualNow
            },
            sleepInterval: { [self] _ in
                if currentRole() == .worker {
                    workerHandoffWaitGate.awaitPass()
                }
            }
        )
    }
}

private struct LiveHandoffMuteReplaySummary: Sendable {
    let executedActions: Set<LiveHandoffMuteAction>
    let stateCount: Int
}

/// Replays Quint ITF traces directly against `ProcessTapAudioEngine`, `CoreAudioPassthroughBackend`,
/// `CoreAudioPassthroughSession`, `passthroughIOProc`, `AtomicHandoffMuteFlag`, and `LiveHandoffMuteState`.
private enum LiveHandoffMuteITFReplayer {
    static func replay(trace: ITFTrace) throws -> LiveHandoffMuteReplaySummary {
        let modelStates = try trace.states.map {
            try LiveHandoffMuteModelState(from: $0, traceName: trace.name)
        }
        guard let initialState = modelStates.first else {
            throw ITFReplayError.invalidFormat(traceName: trace.name, detail: "trace contains no states")
        }
        if let action = initialState.actionTaken, action != LiveHandoffMuteAction.`init`.rawValue {
            throw ITFReplayError.unknownAction(
                traceName: trace.name,
                stateIndex: initialState.stateIndex,
                action: action
            )
        }

        let mockHAL = LiveHandoffMuteMockHAL()
        let monitorFactory = ReplayMonitorFactory()
        let threads = ManagedTestThreadGroup()
        let backend = CoreAudioPassthroughBackend(
            dspConfiguration: DSPConfiguration(fftSize: 256, hopSize: 64),
            spectralProcessor: nil,
            hal: mockHAL.hal
        )

        var engine: ProcessTapAudioEngine? = ProcessTapAudioEngine(
            backend: backend,
            monitorFactory: monitorFactory,
            outputDeviceSelection: .systemDefault,
            reconfigurationDebounceInterval: 0,
            reconfigurationRetryDelay: 0,
            maxReconfigurationRetries: 2,
            currentOutputDeviceProvider: { nil },
            reconfigurationScheduler: { workItem, _ in
                mockHAL.enqueueWorkItem(workItem)
            },
            onWaitForInFlightOperations: {
                mockHAL.callerWaiting.signal()
            }
        )
        weak let weakEngine = engine

        var workerRunning = false
        var workerCompletedPrior = 0
        var disconnectRunning = false
        var disconnectCompletedPrior = 0
        var callerRunning = false
        var callerCompletedPrior = 0

        defer {
            mockHAL.beginShutdown()
            threads.waitAllOrFail(
                timeout: 5.0,
                message: "LiveHandoffMuteITFReplayer background thread failed to terminate"
            )
            engine?.stop()
            engine = nil
        }

        func spawnThread(
            role: ReplayThreadRole,
            onComplete checkpoint: ReplayCheckpoint,
            body: @escaping @Sendable () -> Void
        ) {
            threads.spawn(
                name: "LiveHandoffMute.\(role)",
                onComplete: { checkpoint.signal() },
                body: {
                    mockHAL.setThreadRole(role)
                    defer { mockHAL.setThreadRole(nil) }
                    body()
                }
            )
        }

        func captureSource(for code: Int) throws -> AudioCaptureSource {
            switch code {
            case 1: return .systemAudio
            case 2: return .process(LiveHandoffMuteMockHAL.sourceBProcess)
            default:
                throw ITFReplayError.invalidFormat(
                    traceName: trace.name,
                    detail: "unsupported source code \(code)"
                )
            }
        }

        func waitForCallerStartGateIfNeeded(
            expectedState: LiveHandoffMuteModelState,
            priorGateSeq: Int
        ) throws {
            if (expectedState.callerOp == .startingA || expectedState.callerOp == .startingB)
                && !expectedState.hasInFlightSessionOp
            {
                try mockHAL.callerStartSessionGate.waitForArrival(
                    since: priorGateSeq,
                    traceName: trace.name,
                    stateIndex: expectedState.stateIndex
                )
            }
        }

        var executedActions = Set<LiveHandoffMuteAction>([.`init`])
        try verifyState(
            traceName: trace.name,
            action: .`init`,
            expected: initialState,
            engine: engine,
            weakEngineNil: false,
            mockHAL: mockHAL
        )

        for index in 1..<modelStates.count {
            let prev = modelStates[index - 1]
            let curr = modelStates[index]
            let action = try resolveAction(traceName: trace.name, prev: prev, curr: curr)

            switch action {
            case .`init`:
                throw ITFReplayError.unknownAction(
                    traceName: trace.name,
                    stateIndex: curr.stateIndex,
                    action: "init (valid only at state 0)"
                )

            case .startSourceA, .startSourceB:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                let source = try captureSource(for: action == .startSourceA ? 1 : 2)
                mockHAL.clearFaultPlan(for: nil)
                _ = try activeEngine.start(source: source)

            case .startSessionFailure:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                let source = try captureSource(for: prev.activeSource == 2 ? 2 : 1)
                mockHAL.setFaultPlan(FaultPlan(failDefaultOutputWithUnavailable: true), for: nil)
                defer { mockHAL.clearFaultPlan(for: nil) }
                var didThrow = false
                do {
                    _ = try activeEngine.start(source: source)
                } catch {
                    didThrow = true
                }
                if !didThrow {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "start()", expected: "throw", actual: "succeeded"
                    )
                }

            case .stopEngine:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                activeEngine.stop()

            case .beginStartSourceA, .beginStartSourceB:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                let source = try captureSource(for: action == .beginStartSourceA ? 1 : 2)
                let priorWaiting = mockHAL.callerWaiting.currentCount
                callerCompletedPrior = mockHAL.callerCompleted.currentCount
                callerRunning = true
                spawnThread(role: .deferredCaller, onComplete: mockHAL.callerCompleted) {
                    [weak weakActiveEngine = activeEngine] in
                    guard let scopedEngine = weakActiveEngine else {
                        mockHAL.setLastCallerError(
                            ITFReplayError.stateMismatch(
                                traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                                field: "engine", expected: "alive", actual: "deinitialized before caller start"
                            )
                        )
                        return
                    }
                    do {
                        _ = try scopedEngine.start(source: source)
                        mockHAL.setLastCallerError(nil)
                    } catch {
                        mockHAL.setLastCallerError(error)
                    }
                }
                try mockHAL.callerWaiting.wait(
                    since: priorWaiting,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .beginStopEngine:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                let priorWaiting = mockHAL.callerWaiting.currentCount
                callerCompletedPrior = mockHAL.callerCompleted.currentCount
                callerRunning = true
                spawnThread(role: .deferredCaller, onComplete: mockHAL.callerCompleted) {
                    [weak weakActiveEngine = activeEngine] in
                    weakActiveEngine?.stop()
                }
                try mockHAL.callerWaiting.wait(
                    since: priorWaiting,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .finishStopEngine:
                guard callerRunning else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "callerRunning", expected: "true", actual: "false"
                    )
                }
                try mockHAL.callerCompleted.wait(
                    since: callerCompletedPrior,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )
                callerRunning = false

            case .finishStartSessionSuccess:
                guard callerRunning else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "callerRunning", expected: "true", actual: "false"
                    )
                }
                mockHAL.clearFaultPlan(for: .deferredCaller)
                mockHAL.callerStartSessionGate.openOnce()
                try mockHAL.callerCompleted.wait(
                    since: callerCompletedPrior,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )
                callerRunning = false
                if let err = mockHAL.takeLastCallerError() {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "start()", expected: "success", actual: "threw \(err)"
                    )
                }

            case .finishStartSessionFailure:
                guard callerRunning else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "callerRunning", expected: "true", actual: "false"
                    )
                }
                mockHAL.setFaultPlan(
                    FaultPlan(failDefaultOutputWithUnavailable: true),
                    for: .deferredCaller
                )
                mockHAL.callerStartSessionGate.openOnce()
                try mockHAL.callerCompleted.wait(
                    since: callerCompletedPrior,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )
                mockHAL.clearFaultPlan(for: .deferredCaller)
                callerRunning = false
                if mockHAL.takeLastCallerError() == nil {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "start()", expected: "throw", actual: "succeeded"
                    )
                }

            case .deinitEngine:
                guard threads.waitAll(timeout: 5.0) else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "threads.waitAll", expected: "completed", actual: "timed out"
                    )
                }
                engine = nil
                if weakEngine != nil {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "weakEngine", expected: "nil", actual: "still alive"
                    )
                }

            case .scheduleOutputSwitch:
                guard let activeEngine = engine else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "engine", expected: "alive", actual: "deinitialized"
                    )
                }
                guard let monitor = monitorFactory.latestMonitor else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "monitor", expected: "active", actual: "nil"
                    )
                }
                _ = activeEngine
                monitor.emit(.defaultOutputDeviceChanged)

            case .beginOutputDisconnect:
                guard let monitor = monitorFactory.latestMonitor else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "monitor", expected: "active", actual: "nil"
                    )
                }
                let priorStopSeq = mockHAL.disconnectStopDeviceGate.currentArrivalSequence
                disconnectCompletedPrior = mockHAL.disconnectCompleted.currentCount
                disconnectRunning = true
                spawnThread(role: .disconnect, onComplete: mockHAL.disconnectCompleted) {
                    monitor.emit(.outputDeviceDisconnected(deviceID: LiveHandoffMuteMockHAL.outputDeviceID))
                }
                try mockHAL.disconnectStopDeviceGate.waitForArrival(
                    since: priorStopSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .finishOutputDisconnect:
                guard disconnectRunning else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "disconnectRunning", expected: "true", actual: "false"
                    )
                }
                let priorCallerGate = mockHAL.callerStartSessionGate.currentArrivalSequence
                mockHAL.disconnectStopDeviceGate.openOnce()
                try mockHAL.disconnectCompleted.wait(
                    since: disconnectCompletedPrior,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )
                disconnectRunning = false
                try waitForCallerStartGateIfNeeded(expectedState: curr, priorGateSeq: priorCallerGate)

            case .workerBeginHandoffNonZero, .workerBeginHandoffSilentStream:
                guard mockHAL.hasActiveWorkItem() else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "pendingWorkItem", expected: "non-nil", actual: "nil"
                    )
                }
                let primeValue: Float = action == .workerBeginHandoffNonZero ? 0.5 : 0.0
                let primed = mockHAL.invokeIOProc(
                    frameCount: LiveHandoffMuteMockHAL.primeFrames,
                    sampleValue: primeValue
                )
                if action == .workerBeginHandoffNonZero {
                    let hasNonZero = primed.contains { channel in (channel.last ?? 0) != 0 }
                    if !hasNonZero {
                        throw ITFReplayError.stateMismatch(
                            traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                            field: "primedOutput", expected: "non-zero trailing sample", actual: "zero"
                        )
                    }
                }
                mockHAL.resetClock()
                mockHAL.setHandoffDestroyTracking(active: true, waitExited: false)
                mockHAL.setPauseWorkerOnStopDevice(true)
                let priorWaitSeq = mockHAL.workerHandoffWaitGate.currentArrivalSequence
                workerCompletedPrior = mockHAL.workerCompleted.currentCount
                workerRunning = true
                spawnThread(role: .worker, onComplete: mockHAL.workerCompleted) {
                    _ = mockHAL.performActiveWorkItem()
                }
                try mockHAL.workerHandoffWaitGate.waitForArrival(
                    since: priorWaitSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .workerBeginFromRetainedTap:
                guard mockHAL.hasActiveWorkItem() else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "pendingWorkItem", expected: "non-nil", actual: "nil"
                    )
                }
                let priorStartSeq = mockHAL.workerStartSessionGate.currentArrivalSequence
                workerCompletedPrior = mockHAL.workerCompleted.currentCount
                workerRunning = true
                spawnThread(role: .worker, onComplete: mockHAL.workerCompleted) {
                    _ = mockHAL.performActiveWorkItem()
                }
                try mockHAL.workerStartSessionGate.waitForArrival(
                    since: priorStartSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .ioProcTick:
                let outputs = mockHAL.invokeIOProc(
                    frameCount: LiveHandoffMuteMockHAL.fadeStepFrames,
                    sampleValue: prev.lastOutputNonZero ? 0.5 : 0.0
                )
                if prev.muteSilentFlag {
                    let allZero = outputs.allSatisfy { channel in channel.allSatisfy { $0 == 0 } }
                    if !allZero {
                        throw ITFReplayError.stateMismatch(
                            traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                            field: "ioProcTick.output", expected: "exact zeros", actual: "non-zero sample"
                        )
                    }
                }

            case .workerWaitExitSilent:
                mockHAL.setHandoffDestroyTracking(active: true, waitExited: true)
                let priorStopSeq = mockHAL.workerStopDeviceGate.currentArrivalSequence
                mockHAL.workerHandoffWaitGate.openOnce()
                try mockHAL.workerStopDeviceGate.waitForArrival(
                    since: priorStopSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .workerWaitExitTimeout:
                mockHAL.setHandoffDestroyTracking(active: true, waitExited: true)
                mockHAL.advanceClock(by: 1.0)
                let priorStopSeq = mockHAL.workerStopDeviceGate.currentArrivalSequence
                mockHAL.workerHandoffWaitGate.openOnce()
                try mockHAL.workerStopDeviceGate.waitForArrival(
                    since: priorStopSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .workerWaitExitCancelled:
                mockHAL.setHandoffDestroyTracking(active: true, waitExited: true)
                let priorStopSeq = mockHAL.workerStopDeviceGate.currentArrivalSequence
                mockHAL.workerHandoffWaitGate.openOnce()
                try mockHAL.workerStopDeviceGate.waitForArrival(
                    since: priorStopSeq,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )

            case .workerTeardownAndDetach:
                let cancelled = prev.workerGen != prev.sessionGen
                if cancelled {
                    let priorCallerGate = mockHAL.callerStartSessionGate.currentArrivalSequence
                    mockHAL.workerStopDeviceGate.openOnce()
                    try mockHAL.workerCompleted.wait(
                        since: workerCompletedPrior,
                        traceName: trace.name,
                        stateIndex: curr.stateIndex
                    )
                    workerRunning = false
                    mockHAL.setPauseWorkerOnStopDevice(false)
                    mockHAL.setHandoffDestroyTracking(active: false, waitExited: false)
                    try waitForCallerStartGateIfNeeded(expectedState: curr, priorGateSeq: priorCallerGate)
                } else {
                    let priorStartSeq = mockHAL.workerStartSessionGate.currentArrivalSequence
                    mockHAL.workerStopDeviceGate.openOnce()
                    try mockHAL.workerStartSessionGate.waitForArrival(
                        since: priorStartSeq,
                        traceName: trace.name,
                        stateIndex: curr.stateIndex
                    )
                    mockHAL.setPauseWorkerOnStopDevice(false)
                    mockHAL.setHandoffDestroyTracking(active: false, waitExited: false)
                }

            case .workerStartReuseSuccess,
                .workerStartFallbackFreshSuccess,
                .workerStartRetryableFailure,
                .workerStartFallbackFreshRetryableFailure,
                .workerStartFallbackFreshFailure,
                .workerStartFinalFailure:
                guard workerRunning else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name, stateIndex: curr.stateIndex, action: action.rawValue,
                        field: "workerRunning", expected: "true", actual: "false"
                    )
                }
                let faultPlan = makeFaultPlan(for: action, prev: prev)
                mockHAL.setFaultPlan(faultPlan, for: .worker)
                let priorCallerGate = mockHAL.callerStartSessionGate.currentArrivalSequence
                mockHAL.workerStartSessionGate.openOnce()
                try mockHAL.workerCompleted.wait(
                    since: workerCompletedPrior,
                    traceName: trace.name,
                    stateIndex: curr.stateIndex
                )
                mockHAL.clearFaultPlan(for: .worker)
                workerRunning = false
                try waitForCallerStartGateIfNeeded(expectedState: curr, priorGateSeq: priorCallerGate)
            }

            executedActions.insert(action)
            try verifyState(
                traceName: trace.name,
                action: action,
                expected: curr,
                engine: engine,
                weakEngineNil: weakEngine == nil,
                mockHAL: mockHAL
            )
        }

        return LiveHandoffMuteReplaySummary(executedActions: executedActions, stateCount: modelStates.count)
    }

    private static func makeFaultPlan(
        for action: LiveHandoffMuteAction,
        prev: LiveHandoffMuteModelState
    ) -> FaultPlan {
        switch action {
        case .workerStartReuseSuccess:
            return FaultPlan()
        case .workerStartFallbackFreshSuccess:
            return FaultPlan(failFirstAggregateCreate: prev.workerTap != 0)
        case .workerStartRetryableFailure:
            return FaultPlan(failDefaultOutputWithUnavailable: true)
        case .workerStartFallbackFreshRetryableFailure:
            return FaultPlan(
                failFirstAggregateCreate: true,
                createTapError: .tapCreationFailed(status: OSStatus(-1))
            )
        case .workerStartFallbackFreshFailure:
            return FaultPlan(
                failFirstAggregateCreate: true,
                createTapError: .permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError))
            )
        case .workerStartFinalFailure:
            if prev.workerAttempt >= 2 {
                return FaultPlan(failDefaultOutputWithUnavailable: true)
            }
            if prev.workerTap == 0 {
                return FaultPlan(
                    createTapError: .permissionDenied(status: OSStatus(kAudioHardwareIllegalOperationError))
                )
            }
            return FaultPlan(defaultOutputError: .processNotFound(502))
        default:
            return FaultPlan()
        }
    }

    private static func resolveAction(
        traceName: String,
        prev: LiveHandoffMuteModelState,
        curr: LiveHandoffMuteModelState
    ) throws -> LiveHandoffMuteAction {
        if let rawAction = curr.actionTaken {
            guard let parsed = LiveHandoffMuteAction(rawValue: rawAction) else {
                throw ITFReplayError.unknownAction(
                    traceName: traceName,
                    stateIndex: curr.stateIndex,
                    action: rawAction
                )
            }
            return parsed
        }

        // Infer actions for `quint test --out-itf` traces that omit `mbt::actionTaken`.
        if !prev.isDeinitialized && curr.isDeinitialized {
            return .deinitEngine
        }
        if prev.callerOp == .idle && curr.callerOp == .stopping {
            return .beginStopEngine
        }
        if prev.callerOp == .idle && curr.callerOp == .startingA {
            return .beginStartSourceA
        }
        if prev.callerOp == .idle && curr.callerOp == .startingB {
            return .beginStartSourceB
        }
        if prev.callerOp == .stopping && curr.callerOp == .idle {
            return .finishStopEngine
        }
        if (prev.callerOp == .startingA || prev.callerOp == .startingB) && curr.callerOp == .idle {
            return curr.engineState == .running ? .finishStartSessionSuccess : .finishStartSessionFailure
        }
        if !prev.disconnectAggAlive && curr.disconnectAggAlive {
            return .beginOutputDisconnect
        }
        if prev.disconnectAggAlive && !curr.disconnectAggAlive {
            return .finishOutputDisconnect
        }
        if prev.workerPhase == .idle && curr.workerPhase == .handoffWaiting {
            return curr.lastOutputNonZero ? .workerBeginHandoffNonZero : .workerBeginHandoffSilentStream
        }
        if prev.workerPhase == .idle && curr.workerPhase == .startingSession {
            return .workerBeginFromRetainedTap
        }
        if prev.workerPhase == .handoffWaiting && curr.workerPhase == .readyToTeardown {
            switch curr.waitExitReason {
            case .silent: return .workerWaitExitSilent
            case .timeout: return .workerWaitExitTimeout
            case .cancelled: return .workerWaitExitCancelled
            case .none:
                throw ITFReplayError.unrecognizedTransition(
                    traceName: traceName,
                    stateIndex: curr.stateIndex,
                    detail: "missing waitExitReason on handoffWaiting -> readyToTeardown"
                )
            }
        }
        if prev.workerPhase == .readyToTeardown && curr.workerPhase != .readyToTeardown {
            return .workerTeardownAndDetach
        }
        if prev.workerPhase == .startingSession && curr.workerPhase == .idle {
            if curr.nextTapId > prev.nextTapId {
                return .workerStartFallbackFreshSuccess
            }
            if curr.engineState == .running && curr.engineAggAlive {
                return .workerStartReuseSuccess
            }
            if prev.workerGen != prev.sessionGen {
                return .workerStartReuseSuccess
            }
            if curr.engineState == .reconfiguring {
                return curr.tapReuseFallbackLost && !prev.tapReuseFallbackLost
                    ? .workerStartFallbackFreshRetryableFailure
                    : .workerStartRetryableFailure
            }
            if prev.workerTap != 0 && prev.workerAttempt == 0 {
                return .workerStartFallbackFreshFailure
            }
            return .workerStartFinalFailure
        }
        if prev.muteFlagArmed && curr.muteFlagArmed
            && (curr.muteStateMuted != prev.muteStateMuted
                || curr.fadeRemaining != prev.fadeRemaining
                || curr.muteSilentFlag != prev.muteSilentFlag)
        {
            return .ioProcTick
        }
        if prev.engineState == .running && curr.engineState == .reconfiguring && !curr.disconnectAggAlive {
            return .scheduleOutputSwitch
        }
        if prev.callerOp == .idle && curr.callerOp == .idle && curr.sessionGen == prev.sessionGen + 1 {
            if curr.engineState == .running {
                return curr.activeSource == 1 ? .startSourceA : .startSourceB
            }
            if curr.engineState == .stopped {
                return .stopEngine
            }
        }

        throw ITFReplayError.unrecognizedTransition(
            traceName: traceName,
            stateIndex: curr.stateIndex,
            detail: "cannot infer action between state \(prev.stateIndex) and state \(curr.stateIndex)"
        )
    }

    private static func verifyState(
        traceName: String,
        action: LiveHandoffMuteAction,
        expected: LiveHandoffMuteModelState,
        engine: ProcessTapAudioEngine?,
        weakEngineNil: Bool,
        mockHAL: LiveHandoffMuteMockHAL
    ) throws {
        func fail(_ field: String, expected expectedStr: String, actual actualStr: String) throws -> Never {
            throw ITFReplayError.stateMismatch(
                traceName: traceName,
                stateIndex: expected.stateIndex,
                action: action.rawValue,
                field: field,
                expected: expectedStr,
                actual: actualStr
            )
        }

        let snap = mockHAL.snapshot()

        // 1. Model invariant assertions.
        if expected.prematureAggregateDestroy || snap.prematureAggregateDestroy {
            try fail(
                "NoPrematureAggregateDestroy",
                expected: "false",
                actual: "model=\(expected.prematureAggregateDestroy), hal=\(snap.prematureAggregateDestroy)"
            )
        }
        if expected.doubleDestroyedTap || snap.doubleDestroyedTap {
            try fail(
                "NoDoubleDestroyTap",
                expected: "false",
                actual: "model=\(expected.doubleDestroyedTap), hal=\(snap.doubleDestroyedTap)"
            )
        }
        if !snap.aliveTaps.isDisjoint(with: snap.destroyedTaps) {
            try fail(
                "NoDoubleDestroyTap.overlap",
                expected: "empty",
                actual: "\(snap.aliveTaps.intersection(snap.destroyedTaps).sorted())"
            )
        }
        if snap.maxConcurrentAggregates > 1 {
            try fail(
                "SingleActiveProducer.maxConcurrentAggregates",
                expected: "<= 1",
                actual: "\(snap.maxConcurrentAggregates)"
            )
        }
        if expected.engineState == .running && expected.retainedTap != 0 {
            try fail("TapOwnershipConsistency.retainedTap", expected: "0", actual: "\(expected.retainedTap)")
        }
        if expected.engineAggAlive && (expected.workerAggAlive || expected.disconnectAggAlive) {
            try fail(
                "SingleActiveProducer.modelOverlap",
                expected: "at most one aggregate alive",
                actual: "engine=\(expected.engineAggAlive), worker=\(expected.workerAggAlive), "
                    + "disconnect=\(expected.disconnectAggAlive)"
            )
        }
        if expected.engineState == .running
            && (expected.engineTap == 0 || !expected.aliveTaps.contains(expected.engineTap))
        {
            try fail(
                "NoRawAudioLeakDuringHandoff",
                expected: "engineTap alive while running",
                actual: "engineTap=\(expected.engineTap), alive=\(expected.aliveTaps.sorted())"
            )
        }
        if expected.engineState == .reconfiguring && !expected.tapReuseFallbackLost && expected.aliveTaps.isEmpty {
            try fail(
                "NoRawAudioLeakDuringHandoff",
                expected: "non-empty aliveTaps while reconfiguring",
                actual: "empty"
            )
        }
        if expected.engineState == .stopped && expected.workerPhase == .idle && expected.disconnectTap == 0 {
            if !expected.aliveTaps.isEmpty || !snap.aliveTaps.isEmpty {
                try fail(
                    "NoTapLeakWhenStopped",
                    expected: "empty",
                    actual: "model=\(expected.aliveTaps.sorted()), hal=\(snap.aliveTaps.sorted())"
                )
            }
        }
        if expected.isDeinitialized {
            if !weakEngineNil {
                try fail("deinitEngine", expected: "engine deallocated", actual: "engine still alive")
            }
            if !snap.aliveTaps.isEmpty || snap.aliveAggregateCount != 0 {
                try fail(
                    "NoTapLeakWhenStopped.deinit",
                    expected: "no alive taps or aggregates",
                    actual: "taps=\(snap.aliveTaps.sorted()), aggregates=\(snap.aliveAggregateCount)"
                )
            }
            return
        }

        guard let engine else {
            try fail("engine", expected: "alive", actual: "nil")
        }

        // 2. HAL Tap/Aggregate lifetime parity.
        if snap.nextTapID != expected.nextTapId {
            try fail("nextTapId", expected: "\(expected.nextTapId)", actual: "\(snap.nextTapID)")
        }
        if snap.aliveTaps != expected.aliveTaps {
            try fail("aliveTaps", expected: "\(expected.aliveTaps.sorted())", actual: "\(snap.aliveTaps.sorted())")
        }
        if snap.destroyedTaps != expected.destroyedTaps {
            try fail(
                "destroyedTaps",
                expected: "\(expected.destroyedTaps.sorted())",
                actual: "\(snap.destroyedTaps.sorted())"
            )
        }
        for (tapID, valid) in expected.tapHandleValid {
            if valid != snap.aliveTaps.contains(tapID) {
                try fail(
                    "tapHandleValid[\(tapID)]",
                    expected: "\(valid)",
                    actual: "\(snap.aliveTaps.contains(tapID))"
                )
            }
        }
        let expectedAggCount =
            (expected.engineAggAlive ? 1 : 0)
            + (expected.workerAggAlive ? 1 : 0)
            + (expected.disconnectAggAlive ? 1 : 0)
        if snap.aliveAggregateCount != expectedAggCount {
            try fail(
                "aliveAggregateCount",
                expected: "\(expectedAggCount)",
                actual: "\(snap.aliveAggregateCount)"
            )
        }

        // 3. ProcessTapAudioEngine state parity.
        let actualGen = Int(engine.currentSessionGeneration)
        if actualGen != expected.sessionGen {
            try fail("sessionGen", expected: "\(expected.sessionGen)", actual: "\(actualGen)")
        }

        let actualEngineState: LiveHandoffMuteEngineState
        let actualActiveSource: Int
        let actualReconfigReason: LiveHandoffMuteReconfigReason
        switch engine.state {
        case .stopped:
            actualEngineState = .stopped
            actualActiveSource = 0
            actualReconfigReason = .none
        case .running(let source, _):
            actualEngineState = .running
            switch source {
            case .systemAudio: actualActiveSource = 1
            case .process: actualActiveSource = 2
            }
            actualReconfigReason = .none
        case .reconfiguring(let source, let reason):
            actualEngineState = .reconfiguring
            switch source {
            case .systemAudio: actualActiveSource = 1
            case .process: actualActiveSource = 2
            }
            if case .outputDeviceDisconnected = reason {
                actualReconfigReason = .disconnect
            } else {
                actualReconfigReason = .switch
            }
        }
        if actualEngineState != expected.engineState {
            try fail("engineState", expected: expected.engineState.rawValue, actual: actualEngineState.rawValue)
        }
        if actualActiveSource != expected.activeSource {
            try fail("activeSource", expected: "\(expected.activeSource)", actual: "\(actualActiveSource)")
        }
        if actualReconfigReason != expected.reconfigReason {
            try fail(
                "reconfigReason",
                expected: expected.reconfigReason.rawValue,
                actual: actualReconfigReason.rawValue
            )
        }

        let actualHasSession = engine.hasActiveSession
        if actualHasSession != expected.engineAggAlive {
            try fail("engineAggAlive", expected: "\(expected.engineAggAlive)", actual: "\(actualHasSession)")
        }

        let actualEngineTap = engine.activeSessionTapID.map(Int.init) ?? 0
        if actualEngineTap != expected.engineTap {
            try fail("engineTap", expected: "\(expected.engineTap)", actual: "\(actualEngineTap)")
        }

        let actualRetainedTap = engine.activeRetainedTapID.map(Int.init) ?? 0
        if actualRetainedTap != expected.retainedTap {
            try fail("retainedTap", expected: "\(expected.retainedTap)", actual: "\(actualRetainedTap)")
        }

        // 4. Real-time mute state parity while the worker owns the active Aggregate Device.
        if expected.workerAggAlive {
            guard let muteSnap = mockHAL.renderMuteStateSnapshot() else {
                try fail("renderMuteState", expected: "available while workerAggAlive", actual: "nil")
            }
            if muteSnap.armed != expected.muteFlagArmed {
                try fail("muteFlagArmed", expected: "\(expected.muteFlagArmed)", actual: "\(muteSnap.armed)")
            }
            if muteSnap.muted != expected.muteStateMuted {
                try fail("muteStateMuted", expected: "\(expected.muteStateMuted)", actual: "\(muteSnap.muted)")
            }
            let actualFadeRemainingSteps =
                (muteSnap.remainingFadeFrames + LiveHandoffMuteMockHAL.fadeStepFrames - 1)
                / LiveHandoffMuteMockHAL.fadeStepFrames
            if actualFadeRemainingSteps != expected.fadeRemaining {
                try fail(
                    "fadeRemaining",
                    expected: "\(expected.fadeRemaining)",
                    actual: "\(actualFadeRemainingSteps) (frames=\(muteSnap.remainingFadeFrames))"
                )
            }
            if muteSnap.silentFlag != expected.muteSilentFlag {
                try fail("muteSilentFlag", expected: "\(expected.muteSilentFlag)", actual: "\(muteSnap.silentFlag)")
            }
        }
    }
}

// MARK: - Test Suite

@Suite("LiveHandoffMute ITF Replay Tests")
struct LiveHandoffMuteITFReplayTests {
    private struct RawStateSpec {
        var engineState: String = "stopped"
        var isDeinitialized: Bool = false
        var sessionGen: Int = 0
        var activeSource: Int = 0
        var reconfigReason: String = "none"
        var reconfigAttempt: Int = 0
        var engineTap: Int = 0
        var engineAggAlive: Bool = false
        var retainedTap: Int = 0
        var workerPhase: String = "idle"
        var workerGen: Int = 0
        var workerSource: Int = 0
        var workerAttempt: Int = 0
        var workerTap: Int = 0
        var workerAggAlive: Bool = false
        var callerOp: String = "idle"
        var lastOutputNonZero: Bool = true
        var muteFlagArmed: Bool = false
        var muteStateMuted: Bool = false
        var fadeRemaining: Int = 0
        var muteSilentFlag: Bool = false
        var waitExitReason: String = "none"
        var nextTapId: Int = 1
        var aliveTaps: [Int] = []
        var destroyedTaps: [Int] = []
        var tapHandleValid: [Int: Bool] = [:]
        var tapReuseFallbackLost: Bool = false
        var disconnectTap: Int = 0
        var disconnectGen: Int = 0
        var disconnectAggAlive: Bool = false
        var prematureAggregateDestroy: Bool = false
        var doubleDestroyedTap: Bool = false
        var action: String?
    }

    private static func makeITFJSON(states: [RawStateSpec]) throws -> Data {
        func bigint(_ value: Int) -> [String: String] {
            ["#bigint": String(value)]
        }

        let encodedStates: [[String: Any]] = states.enumerated().map { index, state in
            var obj: [String: Any] = [
                "#meta": ["index": index],
                "LiveHandoffMute::LiveHandoffMuteBase::engineState": state.engineState,
                "LiveHandoffMute::LiveHandoffMuteBase::isDeinitialized": state.isDeinitialized,
                "LiveHandoffMute::LiveHandoffMuteBase::sessionGen": bigint(state.sessionGen),
                "LiveHandoffMute::LiveHandoffMuteBase::activeSource": bigint(state.activeSource),
                "LiveHandoffMute::LiveHandoffMuteBase::reconfigReason": state.reconfigReason,
                "LiveHandoffMute::LiveHandoffMuteBase::reconfigAttempt": bigint(state.reconfigAttempt),
                "LiveHandoffMute::LiveHandoffMuteBase::engineTap": bigint(state.engineTap),
                "LiveHandoffMute::LiveHandoffMuteBase::engineAggAlive": state.engineAggAlive,
                "LiveHandoffMute::LiveHandoffMuteBase::retainedTap": bigint(state.retainedTap),
                "LiveHandoffMute::LiveHandoffMuteBase::workerPhase": state.workerPhase,
                "LiveHandoffMute::LiveHandoffMuteBase::workerGen": bigint(state.workerGen),
                "LiveHandoffMute::LiveHandoffMuteBase::workerSource": bigint(state.workerSource),
                "LiveHandoffMute::LiveHandoffMuteBase::workerAttempt": bigint(state.workerAttempt),
                "LiveHandoffMute::LiveHandoffMuteBase::workerTap": bigint(state.workerTap),
                "LiveHandoffMute::LiveHandoffMuteBase::workerAggAlive": state.workerAggAlive,
                "LiveHandoffMute::LiveHandoffMuteBase::callerOp": state.callerOp,
                "LiveHandoffMute::LiveHandoffMuteBase::lastOutputNonZero": state.lastOutputNonZero,
                "LiveHandoffMute::LiveHandoffMuteBase::muteFlagArmed": state.muteFlagArmed,
                "LiveHandoffMute::LiveHandoffMuteBase::muteStateMuted": state.muteStateMuted,
                "LiveHandoffMute::LiveHandoffMuteBase::fadeRemaining": bigint(state.fadeRemaining),
                "LiveHandoffMute::LiveHandoffMuteBase::muteSilentFlag": state.muteSilentFlag,
                "LiveHandoffMute::LiveHandoffMuteBase::waitExitReason": state.waitExitReason,
                "LiveHandoffMute::LiveHandoffMuteBase::nextTapId": bigint(state.nextTapId),
                "LiveHandoffMute::LiveHandoffMuteBase::aliveTaps": [
                    "#set": state.aliveTaps.sorted().map { bigint($0) }
                ],
                "LiveHandoffMute::LiveHandoffMuteBase::destroyedTaps": [
                    "#set": state.destroyedTaps.sorted().map { bigint($0) }
                ],
                "LiveHandoffMute::LiveHandoffMuteBase::tapHandleValid": [
                    "#map": state.tapHandleValid.sorted(by: { $0.key < $1.key }).map { [bigint($0.key), $0.value] }
                ],
                "LiveHandoffMute::LiveHandoffMuteBase::tapReuseFallbackLost": state.tapReuseFallbackLost,
                "LiveHandoffMute::LiveHandoffMuteBase::disconnectTap": bigint(state.disconnectTap),
                "LiveHandoffMute::LiveHandoffMuteBase::disconnectGen": bigint(state.disconnectGen),
                "LiveHandoffMute::LiveHandoffMuteBase::disconnectAggAlive": state.disconnectAggAlive,
                "LiveHandoffMute::LiveHandoffMuteBase::prematureAggregateDestroy": state.prematureAggregateDestroy,
                "LiveHandoffMute::LiveHandoffMuteBase::doubleDestroyedTap": state.doubleDestroyedTap,
            ]
            if let action = state.action {
                obj["mbt::actionTaken"] = action
                obj["mbt::nondetPicks"] = [String: Any]()
            }
            return obj
        }

        let doc: [String: Any] = [
            "#meta": [
                "format": "ITF",
                "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
                "source": "specs/quint/LiveHandoffMute.qnt",
                "status": "ok",
            ],
            "vars": [],
            "states": encodedStates,
        ]
        return try JSONSerialization.data(withJSONObject: doc)
    }

    @Test("Replays embedded MBT ITF traces covering all 28 LiveHandoffMute actions")
    func replayEmbeddedMBTTracesCoversAllActions() throws {
        var covered = Set<LiveHandoffMuteAction>()

        // Trace 1: startSourceA, switch, non-zero handoff, 2 ioProcTicks, silent exit, teardown, reuse,
        // startSourceB, startSessionFailure, stopEngine, silent stream handoff, timeout, retryable failure,
        // fallback fresh success, fallback fresh retryable failure, final failure.
        let trace1 = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    engineTap: 1, engineAggAlive: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "scheduleOutputSwitch"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: true, muteFlagArmed: true, fadeRemaining: 2,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "workerBeginHandoffNonZero"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: true, muteFlagArmed: true, muteStateMuted: true,
                    fadeRemaining: 1, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "ioProcTick"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: true, muteFlagArmed: true, muteStateMuted: true,
                    fadeRemaining: 0, muteSilentFlag: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "ioProcTick"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "readyToTeardown", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: true, muteFlagArmed: true, muteStateMuted: true,
                    fadeRemaining: 0, muteSilentFlag: true, waitExitReason: "silent", nextTapId: 2,
                    aliveTaps: [1], tapHandleValid: [1: true], action: "workerWaitExitSilent"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "startingSession", workerGen: 1, workerSource: 1, workerTap: 1,
                    lastOutputNonZero: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "workerTeardownAndDetach"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    lastOutputNonZero: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "workerStartReuseSuccess"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 2, activeSource: 2, engineTap: 2, engineAggAlive: true,
                    lastOutputNonZero: true, nextTapId: 3, aliveTaps: [2], destroyedTaps: [1],
                    tapHandleValid: [1: false, 2: true], action: "startSourceB"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 3, activeSource: 0, lastOutputNonZero: true,
                    nextTapId: 3, aliveTaps: [], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false], action: "startSessionFailure"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 4, activeSource: 1, engineTap: 3, engineAggAlive: true,
                    lastOutputNonZero: true, nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    engineTap: 3, engineAggAlive: true, lastOutputNonZero: true, nextTapId: 4, aliveTaps: [3],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false, 3: true],
                    action: "scheduleOutputSwitch"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 4, workerSource: 1, workerTap: 3,
                    workerAggAlive: true, lastOutputNonZero: false, muteFlagArmed: true, fadeRemaining: 2,
                    nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "workerBeginHandoffSilentStream"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "readyToTeardown", workerGen: 4, workerSource: 1, workerTap: 3,
                    workerAggAlive: true, lastOutputNonZero: false, muteFlagArmed: true, fadeRemaining: 2,
                    waitExitReason: "timeout", nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "workerWaitExitTimeout"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "startingSession", workerGen: 4, workerSource: 1, workerTap: 3,
                    lastOutputNonZero: false, nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "workerTeardownAndDetach"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    reconfigAttempt: 1, retainedTap: 3, lastOutputNonZero: false, nextTapId: 4, aliveTaps: [3],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false, 3: true],
                    action: "workerStartRetryableFailure"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    reconfigAttempt: 1, workerPhase: "startingSession", workerGen: 4, workerSource: 1,
                    workerAttempt: 1, workerTap: 3, lastOutputNonZero: false, nextTapId: 4, aliveTaps: [3],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false, 3: true],
                    action: "workerBeginFromRetainedTap"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    reconfigAttempt: 2, lastOutputNonZero: false, nextTapId: 4, aliveTaps: [],
                    destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false],
                    tapReuseFallbackLost: true, action: "workerStartFallbackFreshRetryableFailure"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 4, activeSource: 1, reconfigReason: "switch",
                    reconfigAttempt: 2, workerPhase: "startingSession", workerGen: 4, workerSource: 1,
                    workerAttempt: 2, lastOutputNonZero: false, nextTapId: 4, aliveTaps: [],
                    destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false],
                    tapReuseFallbackLost: true, action: "workerBeginFromRetainedTap"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 4, activeSource: 1, engineTap: 4, engineAggAlive: true,
                    lastOutputNonZero: false, nextTapId: 5, aliveTaps: [4], destroyedTaps: [1, 2, 3],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: true],
                    action: "workerStartFallbackFreshSuccess"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 5, lastOutputNonZero: false, nextTapId: 5,
                    aliveTaps: [], destroyedTaps: [1, 2, 3, 4],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false], action: "stopEngine"
                ),
            ]),
            name: "embedded-mbt-1.itf.json"
        )
        covered.formUnion(try LiveHandoffMuteITFReplayer.replay(trace: trace1).executedActions)

        // Trace 2: beginOutputDisconnect, finishOutputDisconnect, fallbackFreshFailure,
        // beginStopEngine, workerWaitExitCancelled, finishStopEngine,
        // beginStartSourceA + finishStartSessionFailure,
        // beginStartSourceB + finishStartSessionSuccess, workerStartFinalFailure, deinitEngine.
        let trace2 = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "disconnect",
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], disconnectTap: 1, disconnectGen: 1,
                    disconnectAggAlive: true, action: "beginOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 2, callerOp: "stopping", nextTapId: 2, aliveTaps: [1],
                    tapHandleValid: [1: true], disconnectTap: 1, disconnectGen: 1, disconnectAggAlive: true,
                    action: "beginStopEngine"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 2, callerOp: "stopping", nextTapId: 2, aliveTaps: [],
                    destroyedTaps: [1], tapHandleValid: [1: false], action: "finishOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 2, callerOp: "idle", nextTapId: 2, aliveTaps: [],
                    destroyedTaps: [1], tapHandleValid: [1: false], action: "finishStopEngine"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 3, activeSource: 1, engineTap: 2, engineAggAlive: true,
                    nextTapId: 3, aliveTaps: [2], destroyedTaps: [1], tapHandleValid: [1: false, 2: true],
                    action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 3, activeSource: 1, reconfigReason: "disconnect",
                    nextTapId: 3, aliveTaps: [2], destroyedTaps: [1], tapHandleValid: [1: false, 2: true],
                    disconnectTap: 2, disconnectGen: 3, disconnectAggAlive: true, action: "beginOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 4, callerOp: "startingA", nextTapId: 3, aliveTaps: [2],
                    destroyedTaps: [1], tapHandleValid: [1: false, 2: true], disconnectTap: 2, disconnectGen: 3,
                    disconnectAggAlive: true, action: "beginStartSourceA"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 4, callerOp: "startingA", nextTapId: 3, aliveTaps: [],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false], action: "finishOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 4, callerOp: "idle", nextTapId: 3, aliveTaps: [],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false],
                    action: "finishStartSessionFailure"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 5, activeSource: 1, engineTap: 3, engineAggAlive: true,
                    nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 5, activeSource: 1, reconfigReason: "switch",
                    engineTap: 3, engineAggAlive: true, nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "scheduleOutputSwitch"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 5, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 5, workerSource: 1, workerTap: 3,
                    workerAggAlive: true, lastOutputNonZero: true, muteFlagArmed: true, fadeRemaining: 2,
                    nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "workerBeginHandoffNonZero"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 6, workerPhase: "handoffWaiting", workerGen: 5,
                    workerSource: 1, workerTap: 3, workerAggAlive: true, callerOp: "startingB",
                    lastOutputNonZero: true, muteFlagArmed: true, fadeRemaining: 2, nextTapId: 4, aliveTaps: [3],
                    destroyedTaps: [1, 2], tapHandleValid: [1: false, 2: false, 3: true],
                    action: "beginStartSourceB"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 6, workerPhase: "readyToTeardown", workerGen: 5,
                    workerSource: 1, workerTap: 3, workerAggAlive: true, callerOp: "startingB",
                    lastOutputNonZero: true, muteFlagArmed: true, fadeRemaining: 2, waitExitReason: "cancelled",
                    nextTapId: 4, aliveTaps: [3], destroyedTaps: [1, 2],
                    tapHandleValid: [1: false, 2: false, 3: true], action: "workerWaitExitCancelled"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 6, workerPhase: "idle", workerGen: 5, workerSource: 1,
                    callerOp: "startingB", lastOutputNonZero: true, nextTapId: 4, aliveTaps: [],
                    destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false],
                    action: "workerTeardownAndDetach"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 6, activeSource: 2, engineTap: 4, engineAggAlive: true,
                    workerGen: 5, workerSource: 1, lastOutputNonZero: true, nextTapId: 5, aliveTaps: [4],
                    destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false, 4: true],
                    action: "finishStartSessionSuccess"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 6, activeSource: 2, reconfigReason: "disconnect",
                    workerGen: 5, workerSource: 1, lastOutputNonZero: true, nextTapId: 5, aliveTaps: [4],
                    destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false, 4: true],
                    disconnectTap: 4, disconnectGen: 6, disconnectAggAlive: true, action: "beginOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 6, activeSource: 2, reconfigReason: "disconnect",
                    retainedTap: 4, workerGen: 5, workerSource: 1, lastOutputNonZero: true, nextTapId: 5,
                    aliveTaps: [4], destroyedTaps: [1, 2, 3], tapHandleValid: [1: false, 2: false, 3: false, 4: true],
                    action: "finishOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 6, activeSource: 2, reconfigReason: "disconnect",
                    workerPhase: "startingSession", workerGen: 6, workerSource: 2, workerTap: 4,
                    lastOutputNonZero: true, nextTapId: 5, aliveTaps: [4], destroyedTaps: [1, 2, 3],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: true], action: "workerBeginFromRetainedTap"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 7, workerPhase: "idle", workerGen: 6, workerSource: 2,
                    lastOutputNonZero: true, nextTapId: 5, aliveTaps: [], destroyedTaps: [1, 2, 3, 4],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false],
                    action: "workerStartFallbackFreshFailure"
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 8, activeSource: 1, engineTap: 5, engineAggAlive: true,
                    workerGen: 6, workerSource: 2, lastOutputNonZero: true, nextTapId: 6, aliveTaps: [5],
                    destroyedTaps: [1, 2, 3, 4], tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: true],
                    action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 8, activeSource: 1, reconfigReason: "disconnect",
                    workerGen: 6, workerSource: 2, lastOutputNonZero: true, nextTapId: 6, aliveTaps: [5],
                    destroyedTaps: [1, 2, 3, 4], tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: true],
                    disconnectTap: 5, disconnectGen: 8, disconnectAggAlive: true, action: "beginOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 8, activeSource: 1, reconfigReason: "disconnect",
                    retainedTap: 5, workerGen: 6, workerSource: 2, lastOutputNonZero: true, nextTapId: 6,
                    aliveTaps: [5], destroyedTaps: [1, 2, 3, 4],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: true],
                    action: "finishOutputDisconnect"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 8, activeSource: 1, reconfigReason: "disconnect",
                    workerPhase: "startingSession", workerGen: 8, workerSource: 1, workerTap: 5,
                    lastOutputNonZero: true, nextTapId: 6, aliveTaps: [5], destroyedTaps: [1, 2, 3, 4],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: true],
                    action: "workerBeginFromRetainedTap"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 9, workerPhase: "idle", workerGen: 8, workerSource: 1,
                    lastOutputNonZero: true, nextTapId: 6, aliveTaps: [], destroyedTaps: [1, 2, 3, 4, 5],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: false],
                    action: "workerStartFinalFailure"
                ),
                RawStateSpec(
                    engineState: "stopped", isDeinitialized: true, sessionGen: 10, workerGen: 8, workerSource: 1,
                    lastOutputNonZero: true, nextTapId: 6, aliveTaps: [], destroyedTaps: [1, 2, 3, 4, 5],
                    tapHandleValid: [1: false, 2: false, 3: false, 4: false, 5: false], action: "deinitEngine"
                ),
            ]),
            name: "embedded-mbt-2.itf.json"
        )
        covered.formUnion(try LiveHandoffMuteITFReplayer.replay(trace: trace2).executedActions)

        let missing = LiveHandoffMuteAction.fullMBTCoverage.subtracting(covered)
        #expect(missing.isEmpty, "Missing MBT actions: \(missing.map(\.rawValue).sorted())")
    }

    @Test("Replays embedded quint-test ITF traces without mbt::actionTaken metadata")
    func replayEmbeddedQuintTestTracesWithoutMBTMetadata() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    engineTap: 1, engineAggAlive: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: false, muteFlagArmed: true, fadeRemaining: 2,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "handoffWaiting", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: false, muteFlagArmed: true, muteStateMuted: true,
                    fadeRemaining: 0, muteSilentFlag: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "readyToTeardown", workerGen: 1, workerSource: 1, workerTap: 1,
                    workerAggAlive: true, lastOutputNonZero: false, muteFlagArmed: true, muteStateMuted: true,
                    fadeRemaining: 0, muteSilentFlag: true, waitExitReason: "silent", nextTapId: 2,
                    aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    workerPhase: "startingSession", workerGen: 1, workerSource: 1, workerTap: 1,
                    lastOutputNonZero: false, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    lastOutputNonZero: false, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true]
                ),
                RawStateSpec(
                    engineState: "stopped", isDeinitialized: true, sessionGen: 2, lastOutputNonZero: false,
                    nextTapId: 2, aliveTaps: [], destroyedTaps: [1], tapHandleValid: [1: false]
                ),
            ]),
            name: "embedded-test.itf.json"
        )
        let summary = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        #expect(summary.stateCount == 9)
        #expect(summary.executedActions.contains(.workerBeginHandoffSilentStream))
        #expect(summary.executedActions.contains(.workerWaitExitSilent))
        #expect(summary.executedActions.contains(.workerStartReuseSuccess))
        #expect(summary.executedActions.contains(.deinitEngine))
    }

    @Test("Detects premature aggregate destroy drift matching LiveHandoffMuteBuggyPrematureDestroy")
    func detectsPrematureAggregateDestroyDrift() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], prematureAggregateDestroy: true,
                    action: "startSourceA"
                ),
            ]),
            name: "buggy-premature-destroy.itf.json"
        )
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, _, _, let field, _, _) = error else {
            Issue.record("Expected stateMismatch, got \(String(describing: error))")
            return
        }
        #expect(field == "NoPrematureAggregateDestroy")
    }

    @Test("Detects tap leak when stopped drift matching LiveHandoffMuteBuggyRetryLeak")
    func detectsRetryExhaustionTapLeakDrift() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "stopped", sessionGen: 2, nextTapId: 2, aliveTaps: [1],
                    tapHandleValid: [1: true], action: "stopEngine"
                ),
            ]),
            name: "buggy-retry-leak.itf.json"
        )
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, _, _, let field, _, _) = error else {
            Issue.record("Expected stateMismatch, got \(String(describing: error))")
            return
        }
        #expect(field == "NoTapLeakWhenStopped")
    }

    @Test("Detects raw audio leak during handoff drift matching LiveHandoffMuteBuggyHandoffLeak")
    func detectsHandoffRawAudioLeakDrift() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], action: "startSourceA"
                ),
                RawStateSpec(
                    engineState: "reconfiguring", sessionGen: 1, activeSource: 1, reconfigReason: "switch",
                    nextTapId: 2, aliveTaps: [], destroyedTaps: [1], tapHandleValid: [1: false],
                    action: "scheduleOutputSwitch"
                ),
            ]),
            name: "buggy-handoff-leak.itf.json"
        )
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, _, _, let field, _, _) = error else {
            Issue.record("Expected stateMismatch, got \(String(describing: error))")
            return
        }
        #expect(field == "NoRawAudioLeakDuringHandoff")
    }

    @Test("Detects double destroy tap drift matching LiveHandoffMuteBuggyDoubleDestroy")
    func detectsDoubleDestroyTapDrift() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true], doubleDestroyedTap: true,
                    action: "startSourceA"
                ),
            ]),
            name: "buggy-double-destroy.itf.json"
        )
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, _, _, let field, _, _) = error else {
            Issue.record("Expected stateMismatch, got \(String(describing: error))")
            return
        }
        #expect(field == "NoDoubleDestroyTap")
    }

    @Test("Detects single active producer drift matching LiveHandoffMuteBuggyNoLifecycleSync")
    func detectsSingleActiveProducerDrift() throws {
        let trace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(
                    engineState: "running", sessionGen: 1, activeSource: 1, engineTap: 1, engineAggAlive: true,
                    workerAggAlive: true, nextTapId: 2, aliveTaps: [1], tapHandleValid: [1: true],
                    action: "startSourceA"
                ),
            ]),
            name: "buggy-single-producer.itf.json"
        )
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, _, _, let field, _, _) = error else {
            Issue.record("Expected stateMismatch, got \(String(describing: error))")
            return
        }
        #expect(field == "SingleActiveProducer.modelOverlap")
    }

    @Test("Rejects invalid enum values, map type mismatches, and unknown actions")
    func rejectsInvalidTraceValuesAndUnknownActions() throws {
        let badEngineState = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [RawStateSpec(engineState: "bogus", action: "init")]),
            name: "bad-engine-state.itf.json"
        )
        let badEngineError = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: badEngineState)
        }
        #expect(badEngineError?.description.contains("engineState") == true)

        let badWorkerPhase = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [RawStateSpec(workerPhase: "bogus", action: "init")]),
            name: "bad-worker-phase.itf.json"
        )
        let badWorkerError = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: badWorkerPhase)
        }
        #expect(badWorkerError?.description.contains("workerPhase") == true)

        let badMapJSON = """
            {
              "#meta": {"format": "ITF", "status": "ok"},
              "vars": [],
              "states": [{
                "#meta": {"index": 0},
                "tapHandleValid": {"#map": [[{"#bigint": "1"}, {"#bigint": "1"}]]}
              }]
            }
            """.data(using: .utf8)!
        let badMapTrace = try ITFTrace.decode(data: badMapJSON, name: "bad-map.itf.json")
        let badMapError = #expect(throws: ITFReplayError.self) {
            _ = try badMapTrace.states[0].intBoolMapValue(forVariable: "tapHandleValid", traceName: "bad-map.itf.json")
        }
        #expect(badMapError?.description.contains("map<int, bool>") == true)

        let unknownAction = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(action: "init"),
                RawStateSpec(action: "bogusAction"),
            ]),
            name: "unknown-action.itf.json"
        )
        let unknownActionError = #expect(throws: ITFReplayError.self) {
            _ = try LiveHandoffMuteITFReplayer.replay(trace: unknownAction)
        }
        #expect(unknownActionError?.description.contains("bogusAction") == true)
    }

    @Test(
        "Replays Quint-generated ITF traces from PHASLIT_QUINT_ITF_DIR against LiveHandoffMute",
        .enabled(if: ITFExternalTraceEnvironment.isEnabled)
    )
    func replayExternalQuintITFTraces() throws {
        let traceURLs = try ITFExternalTraceEnvironment.loadTraceURLs(forTarget: "LiveHandoffMute")
        #expect(!traceURLs.isEmpty)

        let traces = try traceURLs.map { traceURL in
            let data = try Data(contentsOf: traceURL)
            let trace = try ITFTrace.decode(data: data, name: traceURL.lastPathComponent)
            #expect(trace.states.count >= 2)
            return trace
        }

        var allActions = Set<LiveHandoffMuteAction>()
        for _ in 0..<ITFExternalTraceEnvironment.replayIterations {
            for trace in traces {
                let summary = try LiveHandoffMuteITFReplayer.replay(trace: trace)
                allActions.formUnion(summary.executedActions)
            }
        }

        if ITFExternalTraceEnvironment.expectsFullCoverage {
            let missing = LiveHandoffMuteAction.fullMBTCoverage.subtracting(allActions)
            #expect(
                missing.isEmpty,
                "Missing expected MBT actions across external traces: \(missing.map(\.rawValue).sorted())"
            )
        }
    }
}

// MARK: - Buffer List Helpers

private func withMockAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafePointer<AudioBufferList>) -> Void
) {
    withMockMutableAudioBufferList(buffers: buffers) { mutablePointer, _ in
        body(UnsafePointer(mutablePointer))
    }
}

private func withMockMutableAudioBufferList(
    buffers: [(channels: UInt32, samples: [Float])],
    body: (UnsafeMutablePointer<AudioBufferList>, () -> [[Float]]) -> Void
) {
    let bufferCount = buffers.count
    let byteSize =
        MemoryLayout<AudioBufferList>.size + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.stride
    let rawList = UnsafeMutableRawPointer.allocate(
        byteCount: byteSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawList.deallocate() }

    var allocated: [(UnsafeMutablePointer<Float>, Int)] = []
    defer {
        for (ptr, _) in allocated {
            ptr.deallocate()
        }
    }

    let listPointer = rawList.assumingMemoryBound(to: AudioBufferList.self)
    listPointer.pointee.mNumberBuffers = UInt32(bufferCount)
    let audioBuffers = UnsafeMutableAudioBufferListPointer(listPointer)
    for (index, item) in buffers.enumerated() {
        let ptr = UnsafeMutablePointer<Float>.allocate(capacity: max(1, item.samples.count))
        for (i, sample) in item.samples.enumerated() {
            ptr[i] = sample
        }
        allocated.append((ptr, item.samples.count))
        audioBuffers[index] = AudioBuffer(
            mNumberChannels: item.channels,
            mDataByteSize: UInt32(item.samples.count * MemoryLayout<Float>.size),
            mData: ptr
        )
    }

    body(listPointer) {
        allocated.map { ptr, count in
            Array(UnsafeBufferPointer(start: ptr, count: count))
        }
    }
}
