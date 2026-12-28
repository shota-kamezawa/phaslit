import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitITFTestSupport
import PhaslitLiveCapture
import Testing

@testable import PhaslitApplication

/// Intermediate phases defined by `specs/quint/AudioInputCoordinator.qnt`.
private enum AudioInputCoordinatorPhase: String, Equatable, Sendable {
    case idle
    case switchTeardownLive
    case switchTeardownFile
    case startLive
    case playFile
    case updateDSPActive
}

/// Decoded model state corresponding to `specs/quint/AudioInputCoordinator.qnt`.
private struct AudioInputCoordinatorModelState: Equatable, Sendable {
    let stateIndex: Int
    let mode: AudioInputMode
    let phase: AudioInputCoordinatorPhase
    let liveIO: Bool
    let fileLoaded: Bool
    let fileIO: Bool
    let filePlaying: Bool
    let liveHandler: Bool
    let fileHandler: Bool
    let liveConfig: DSPConfiguration
    let fileConfig: DSPConfiguration
    let prevLiveConfig: DSPConfiguration
    let prevFileConfig: DSPConfiguration
    let pendingConfig: DSPConfiguration
    let updatingMode: AudioInputMode
    let isShutdown: Bool
    let releaseOrderViolated: Bool
    let actionTaken: String?

    init(from state: ITFState, traceName: String) throws {
        self.stateIndex = state.index
        self.mode = try Self.parseMode(
            raw: state.stringValue(forVariable: "mode", traceName: traceName),
            variable: "mode",
            stateIndex: state.index,
            traceName: traceName
        )
        let rawPhase = try state.stringValue(forVariable: "phase", traceName: traceName)
        guard let parsedPhase = AudioInputCoordinatorPhase(rawValue: rawPhase) else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: state.index,
                variable: "phase",
                expected: "AudioInputCoordinatorPhase",
                actual: rawPhase
            )
        }
        self.phase = parsedPhase
        self.liveIO = try state.boolValue(forVariable: "liveIO", traceName: traceName)
        self.fileLoaded = try state.boolValue(forVariable: "fileLoaded", traceName: traceName)
        self.fileIO = try state.boolValue(forVariable: "fileIO", traceName: traceName)
        self.filePlaying = try state.boolValue(forVariable: "filePlaying", traceName: traceName)
        self.liveHandler = try state.boolValue(forVariable: "liveHandler", traceName: traceName)
        self.fileHandler = try state.boolValue(forVariable: "fileHandler", traceName: traceName)
        self.liveConfig = try Self.parseConfig(
            raw: state.intValue(forVariable: "liveConfig", traceName: traceName),
            variable: "liveConfig",
            stateIndex: state.index,
            traceName: traceName
        )
        self.fileConfig = try Self.parseConfig(
            raw: state.intValue(forVariable: "fileConfig", traceName: traceName),
            variable: "fileConfig",
            stateIndex: state.index,
            traceName: traceName
        )
        self.prevLiveConfig = try Self.parseConfig(
            raw: state.intValue(forVariable: "prevLiveConfig", traceName: traceName),
            variable: "prevLiveConfig",
            stateIndex: state.index,
            traceName: traceName
        )
        self.prevFileConfig = try Self.parseConfig(
            raw: state.intValue(forVariable: "prevFileConfig", traceName: traceName),
            variable: "prevFileConfig",
            stateIndex: state.index,
            traceName: traceName
        )
        self.pendingConfig = try Self.parseConfig(
            raw: state.intValue(forVariable: "pendingConfig", traceName: traceName),
            variable: "pendingConfig",
            stateIndex: state.index,
            traceName: traceName
        )
        self.updatingMode = try Self.parseMode(
            raw: state.stringValue(forVariable: "updatingMode", traceName: traceName),
            variable: "updatingMode",
            stateIndex: state.index,
            traceName: traceName
        )
        self.isShutdown = try state.boolValue(forVariable: "isShutdown", traceName: traceName)
        self.releaseOrderViolated = try state.boolValue(
            forVariable: "releaseOrderViolated",
            traceName: traceName
        )
        self.actionTaken = state.actionTaken
    }

    func hasEqualObservableVariables(to other: AudioInputCoordinatorModelState) -> Bool {
        mode == other.mode
            && phase == other.phase
            && liveIO == other.liveIO
            && fileLoaded == other.fileLoaded
            && fileIO == other.fileIO
            && filePlaying == other.filePlaying
            && liveHandler == other.liveHandler
            && fileHandler == other.fileHandler
            && liveConfig == other.liveConfig
            && fileConfig == other.fileConfig
            && prevLiveConfig == other.prevLiveConfig
            && prevFileConfig == other.prevFileConfig
            && pendingConfig == other.pendingConfig
            && updatingMode == other.updatingMode
            && isShutdown == other.isShutdown
            && releaseOrderViolated == other.releaseOrderViolated
    }

    private static func parseMode(
        raw: String,
        variable: String,
        stateIndex: Int,
        traceName: String
    ) throws -> AudioInputMode {
        guard let parsed = AudioInputMode(rawValue: raw) else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: stateIndex,
                variable: variable,
                expected: "AudioInputMode ('liveCapture' | 'filePlayback')",
                actual: raw
            )
        }
        return parsed
    }

    private static func parseConfig(
        raw: Int,
        variable: String,
        stateIndex: Int,
        traceName: String
    ) throws -> DSPConfiguration {
        switch raw {
        case 1:
            return .standard
        case 2:
            return .lowLatency
        default:
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: stateIndex,
                variable: variable,
                expected: "DSP config code (1 | 2)",
                actual: "\(raw)"
            )
        }
    }
}

/// Actions defined by `AudioInputCoordinatorBase` plus an inferred no-op step for `quint test --out-itf`
/// traces that omit `mbt::actionTaken`.
private enum AudioInputCoordinatorAction: String, Hashable, Sendable {
    case `init`
    case switchModeSame
    case beginSwitchToFile
    case finishSwitchTeardownLive
    case beginSwitchToLive
    case finishSwitchTeardownFile
    case beginStartLiveCapture
    case finishStartLiveCaptureSuccess
    case finishStartLiveCaptureFailure
    case beginLoadAudioFileSuccess
    case loadAudioFileFailure
    case beginPlayFile
    case finishPlayFileSuccess
    case finishPlayFileFailure
    case stopLiveCapture
    case pauseFile
    case stopFile
    case unloadFile
    case stopAll
    case shutdown
    case beginUpdateDSPConfig
    case updateDSPConfigInactiveReject
    case finishUpdateDSPConfigSuccess
    case finishUpdateDSPConfigFailRollback
    case inferredNoOp

    static let fullMBTCoverage: Set<AudioInputCoordinatorAction> = [
        .switchModeSame,
        .beginSwitchToFile,
        .finishSwitchTeardownLive,
        .beginSwitchToLive,
        .finishSwitchTeardownFile,
        .beginStartLiveCapture,
        .finishStartLiveCaptureSuccess,
        .finishStartLiveCaptureFailure,
        .beginLoadAudioFileSuccess,
        .loadAudioFileFailure,
        .beginPlayFile,
        .finishPlayFileSuccess,
        .finishPlayFileFailure,
        .stopLiveCapture,
        .pauseFile,
        .stopFile,
        .unloadFile,
        .stopAll,
        .shutdown,
        .beginUpdateDSPConfig,
        .updateDSPConfigInactiveReject,
        .finishUpdateDSPConfigSuccess,
        .finishUpdateDSPConfigFailRollback,
    ]
}

private final class EventHandlerSentinel: @unchecked Sendable {}

private final class WeakSentinelBox: @unchecked Sendable {
    weak var value: EventHandlerSentinel?

    init(_ value: EventHandlerSentinel) {
        self.value = value
    }
}

private final class ReplayLifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var simultaneousIOViolationDetail: String?

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func recordSimultaneousIOViolation(_ detail: String) {
        lock.lock()
        if simultaneousIOViolationDetail == nil {
            simultaneousIOViolationDetail = detail
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        events.removeAll()
        simultaneousIOViolationDetail = nil
        lock.unlock()
    }

    func snapshot() -> (events: [String], violation: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (events, simultaneousIOViolationDetail)
    }
}

private struct CoordinatorITFReplaySummary: Sendable {
    let executedActions: Set<AudioInputCoordinatorAction>
    let stateCount: Int
}

/// Replays Quint ITF traces directly against the real `AudioInputCoordinator` with mock I/O backends.
private enum AudioInputCoordinatorITFReplayer {
    private static let sampleTrackURL = URL(fileURLWithPath: "/tmp/itf-track.wav")
    private static let missingTrackURL = URL(fileURLWithPath: "/tmp/itf-missing.wav")
    private static let invalidDSPConfiguration = DSPConfiguration(fftSize: 1024, hopSize: 1024)

    static func replay(trace: ITFTrace) throws -> CoordinatorITFReplaySummary {
        let modelStates = try trace.states.map {
            try AudioInputCoordinatorModelState(from: $0, traceName: trace.name)
        }
        guard let initialState = modelStates.first else {
            throw ITFReplayError.invalidFormat(traceName: trace.name, detail: "trace contains no states")
        }
        if let action = initialState.actionTaken, action != AudioInputCoordinatorAction.`init`.rawValue {
            throw ITFReplayError.unknownAction(
                traceName: trace.name,
                stateIndex: initialState.stateIndex,
                action: action
            )
        }

        let liveBackend = MockCoordinatorLiveBackend()
        let fileBackend = MockFilePlaybackBackend()
        let recorder = ReplayLifecycleRecorder()

        liveBackend.onLifecycleEvent = { event in
            recorder.append(event)
            if event == "live.start", fileBackend.hasActivePlaybackGraph {
                recorder.recordSimultaneousIOViolation("live.start fired while file playback graph remained active")
            }
        }
        fileBackend.onLifecycleEvent = { event in
            recorder.append(event)
            if event == "file.play", liveBackend.createdSessions.contains(where: { $0.teardownCount == 0 }) {
                recorder.recordSimultaneousIOViolation("file.play fired while a live capture session remained active")
            }
        }

        let coordinator = AudioInputCoordinator(
            liveEngine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend)
        )
        defer { coordinator.shutdown() }

        let liveHandlerSentinel = installLiveHandler(on: coordinator.liveEngine)
        coordinator.fileEngine.setEventHandler { _ in }

        var executedActions = Set<AudioInputCoordinatorAction>([.`init`])

        try verifyIdleState(
            traceName: trace.name,
            action: .`init`,
            expected: initialState,
            coordinator: coordinator,
            fileBackend: fileBackend,
            liveHandlerSentinel: liveHandlerSentinel,
            recorder: recorder
        )

        var index = 1
        while index < modelStates.count {
            let prev = modelStates[index - 1]
            let curr = modelStates[index]
            let action = try resolveAction(traceName: trace.name, prev: prev, curr: curr)
            recorder.reset()

            if isIntermediateBeginAction(action, prev: prev, curr: curr) {
                try verifyIntermediateState(
                    traceName: trace.name,
                    action: action,
                    prev: prev,
                    curr: curr
                )

                if index + 1 < modelStates.count {
                    let next = modelStates[index + 1]
                    let nextAction = try resolveAction(traceName: trace.name, prev: curr, curr: next)
                    try executePairedTransition(
                        traceName: trace.name,
                        beginAction: action,
                        finishAction: nextAction,
                        prev: prev,
                        intermediate: curr,
                        final: next,
                        coordinator: coordinator,
                        liveBackend: liveBackend,
                        fileBackend: fileBackend,
                        recorder: recorder
                    )
                    executedActions.insert(action)
                    executedActions.insert(nextAction)
                    try verifyIdleState(
                        traceName: trace.name,
                        action: nextAction,
                        expected: next,
                        coordinator: coordinator,
                        fileBackend: fileBackend,
                        liveHandlerSentinel: liveHandlerSentinel,
                        recorder: recorder
                    )
                    index += 2
                    continue
                }

                // Trace ended mid-phase: execute the real Swift method to completion and verify post-state.
                let expectedPostState = try executeTruncatedBeginTransition(
                    traceName: trace.name,
                    beginAction: action,
                    prev: prev,
                    intermediate: curr,
                    coordinator: coordinator,
                    liveBackend: liveBackend,
                    fileBackend: fileBackend,
                    recorder: recorder
                )
                executedActions.insert(action)
                try verifyIdleState(
                    traceName: trace.name,
                    action: action,
                    expected: expectedPostState,
                    coordinator: coordinator,
                    fileBackend: fileBackend,
                    liveHandlerSentinel: liveHandlerSentinel,
                    recorder: recorder
                )
                index += 1
                continue
            }

            try executeSingleStepAction(
                traceName: trace.name,
                action: action,
                prev: prev,
                curr: curr,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            executedActions.insert(action)
            try verifyIdleState(
                traceName: trace.name,
                action: action,
                expected: curr,
                coordinator: coordinator,
                fileBackend: fileBackend,
                liveHandlerSentinel: liveHandlerSentinel,
                recorder: recorder
            )
            index += 1
        }

        return CoordinatorITFReplaySummary(executedActions: executedActions, stateCount: modelStates.count)
    }

    @inline(never)
    private static func installLiveHandler(on engine: ProcessTapAudioEngine) -> WeakSentinelBox {
        let sentinel = EventHandlerSentinel()
        engine.setEventHandler { _ in
            withExtendedLifetime(sentinel) {}
        }
        return WeakSentinelBox(sentinel)
    }

    private static func isIntermediateBeginAction(
        _ action: AudioInputCoordinatorAction,
        prev: AudioInputCoordinatorModelState,
        curr: AudioInputCoordinatorModelState
    ) -> Bool {
        switch action {
        case .beginSwitchToFile,
            .beginSwitchToLive,
            .beginStartLiveCapture,
            .beginPlayFile,
            .beginUpdateDSPConfig:
            return true
        case .beginLoadAudioFileSuccess:
            return prev.mode == .liveCapture || curr.phase == .switchTeardownLive
        default:
            return false
        }
    }

    private static func executePairedTransition(
        traceName: String,
        beginAction: AudioInputCoordinatorAction,
        finishAction: AudioInputCoordinatorAction,
        prev: AudioInputCoordinatorModelState,
        intermediate: AudioInputCoordinatorModelState,
        final: AudioInputCoordinatorModelState,
        coordinator: AudioInputCoordinator,
        liveBackend: MockCoordinatorLiveBackend,
        fileBackend: MockFilePlaybackBackend,
        recorder: ReplayLifecycleRecorder
    ) throws {
        func fail(
            _ field: String,
            expected: String,
            actual: String
        ) throws -> Never {
            throw ITFReplayError.stateMismatch(
                traceName: traceName,
                stateIndex: final.stateIndex,
                action: "\(beginAction.rawValue)+\(finishAction.rawValue)",
                field: field,
                expected: expected,
                actual: actual
            )
        }

        switch (beginAction, finishAction) {
        case (.beginSwitchToFile, .finishSwitchTeardownLive):
            coordinator.switchMode(to: .filePlayback)
            let snap = recorder.snapshot()
            if prev.liveIO && !snap.events.contains("live.teardown") {
                try fail("lifecycleEvents", expected: "contains live.teardown", actual: "\(snap.events)")
            }

        case (.beginLoadAudioFileSuccess, .finishSwitchTeardownLive):
            _ = try coordinator.loadAudioFile(at: sampleTrackURL)
            let snap = recorder.snapshot()
            if prev.liveIO && !snap.events.contains("live.teardown") {
                try fail("lifecycleEvents", expected: "contains live.teardown", actual: "\(snap.events)")
            }

        case (.beginSwitchToLive, .finishSwitchTeardownFile):
            coordinator.switchMode(to: .liveCapture)
            let snap = recorder.snapshot()
            if !snap.events.contains("file.release") {
                try fail("lifecycleEvents", expected: "contains file.release", actual: "\(snap.events)")
            }

        case (.beginStartLiveCapture, .finishStartLiveCaptureSuccess):
            _ = try coordinator.startLiveCapture(source: .systemAudio)
            let snap = recorder.snapshot()
            guard let releaseIdx = snap.events.firstIndex(of: "file.release"),
                let startIdx = snap.events.firstIndex(of: "live.start"),
                releaseIdx < startIdx
            else {
                try fail(
                    "lifecycleEvents",
                    expected: "file.release strictly before live.start",
                    actual: "\(snap.events)"
                )
            }
            if prev.liveIO {
                guard let teardownIdx = snap.events.firstIndex(of: "live.teardown"),
                    teardownIdx < startIdx
                else {
                    try fail(
                        "lifecycleEvents",
                        expected: "live.teardown strictly before live.start",
                        actual: "\(snap.events)"
                    )
                }
            }

        case (.beginStartLiveCapture, .finishStartLiveCaptureFailure):
            liveBackend.nextStartError = .unsupportedAudioFormat(description: "ITF simulated live start failure")
            var didThrow = false
            do {
                _ = try coordinator.startLiveCapture(source: .systemAudio)
            } catch {
                didThrow = true
            }
            if !didThrow {
                try fail("startLiveCapture()", expected: "throw", actual: "succeeded")
            }
            if liveBackend.nextStartError != nil {
                try fail("liveBackend.nextStartError", expected: "nil (consumed)", actual: "unconsumed")
            }
            let snap = recorder.snapshot()
            if !snap.events.contains("file.release") || snap.events.contains("live.start") {
                try fail(
                    "lifecycleEvents",
                    expected: "contains file.release and no live.start",
                    actual: "\(snap.events)"
                )
            }

        case (.beginPlayFile, .finishPlayFileSuccess):
            try coordinator.playFile()
            let snap = recorder.snapshot()
            guard let playIdx = snap.events.firstIndex(of: "file.play") else {
                try fail("lifecycleEvents", expected: "contains file.play", actual: "\(snap.events)")
            }
            if prev.liveIO {
                guard let teardownIdx = snap.events.firstIndex(of: "live.teardown"),
                    teardownIdx < playIdx
                else {
                    try fail(
                        "lifecycleEvents",
                        expected: "live.teardown strictly before file.play",
                        actual: "\(snap.events)"
                    )
                }
            }

        case (.beginPlayFile, .finishPlayFileFailure):
            if prev.fileLoaded {
                fileBackend.nextPlayError = .engineSetupFailed(description: "ITF simulated file play failure")
            }
            var didThrow = false
            do {
                try coordinator.playFile()
            } catch {
                didThrow = true
            }
            if !didThrow {
                try fail("playFile()", expected: "throw", actual: "succeeded")
            }
            if prev.fileLoaded && fileBackend.nextPlayError != nil {
                try fail("fileBackend.nextPlayError", expected: "nil (consumed)", actual: "unconsumed")
            }
            let snap = recorder.snapshot()
            if snap.events.contains("file.play") {
                try fail("lifecycleEvents", expected: "no file.play", actual: "\(snap.events)")
            }
            if prev.liveIO && !snap.events.contains("live.teardown") {
                try fail("lifecycleEvents", expected: "contains live.teardown", actual: "\(snap.events)")
            }

        case (.beginUpdateDSPConfig, .finishUpdateDSPConfigSuccess):
            try coordinator.updateDSPConfiguration(intermediate.pendingConfig)

        case (.beginUpdateDSPConfig, .finishUpdateDSPConfigFailRollback):
            switch intermediate.updatingMode {
            case .liveCapture:
                liveBackend.nextStartError = .unsupportedAudioFormat(
                    description: "ITF simulated live DSP restart failure"
                )
            case .filePlayback:
                fileBackend.nextUpdateDSPConfigurationError = .engineSetupFailed(
                    description: "ITF simulated file DSP update failure"
                )
            }
            var didThrow = false
            do {
                try coordinator.updateDSPConfiguration(intermediate.pendingConfig)
            } catch {
                didThrow = true
            }
            if !didThrow {
                try fail("updateDSPConfiguration()", expected: "throw", actual: "succeeded")
            }
            if intermediate.updatingMode == .liveCapture && liveBackend.nextStartError != nil {
                try fail("liveBackend.nextStartError", expected: "nil (consumed)", actual: "unconsumed")
            }
            if intermediate.updatingMode == .filePlayback && fileBackend.nextUpdateDSPConfigurationError != nil {
                try fail(
                    "fileBackend.nextUpdateDSPConfigurationError",
                    expected: "nil (consumed)",
                    actual: "unconsumed"
                )
            }

        default:
            throw ITFReplayError.unrecognizedTransition(
                traceName: traceName,
                stateIndex: final.stateIndex,
                detail: "unexpected paired transition \(beginAction.rawValue) -> \(finishAction.rawValue)"
            )
        }
    }

    private static func executeTruncatedBeginTransition(
        traceName: String,
        beginAction: AudioInputCoordinatorAction,
        prev: AudioInputCoordinatorModelState,
        intermediate: AudioInputCoordinatorModelState,
        coordinator: AudioInputCoordinator,
        liveBackend: MockCoordinatorLiveBackend,
        fileBackend: MockFilePlaybackBackend,
        recorder: ReplayLifecycleRecorder
    ) throws -> AudioInputCoordinatorModelState {
        switch beginAction {
        case .beginSwitchToFile:
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: .finishSwitchTeardownLive,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                liveIO: false
            )

        case .beginLoadAudioFileSuccess:
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: .finishSwitchTeardownLive,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                liveIO: false
            )

        case .beginSwitchToLive:
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: .finishSwitchTeardownFile,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                fileIO: false,
                filePlaying: false
            )

        case .beginStartLiveCapture:
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: .finishStartLiveCaptureSuccess,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                liveIO: true,
                fileIO: false,
                filePlaying: false
            )

        case .beginPlayFile:
            let finishAction: AudioInputCoordinatorAction =
                prev.fileLoaded ? .finishPlayFileSuccess : .finishPlayFileFailure
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: finishAction,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                liveIO: false,
                fileIO: prev.fileLoaded,
                filePlaying: prev.fileLoaded
            )

        case .beginUpdateDSPConfig:
            try executePairedTransition(
                traceName: traceName,
                beginAction: beginAction,
                finishAction: .finishUpdateDSPConfigSuccess,
                prev: prev,
                intermediate: intermediate,
                final: intermediate,
                coordinator: coordinator,
                liveBackend: liveBackend,
                fileBackend: fileBackend,
                recorder: recorder
            )
            let updatedFileIO =
                (intermediate.updatingMode == .filePlayback && !intermediate.filePlaying)
                ? false
                : intermediate.fileIO
            return AudioInputCoordinatorModelState(
                copying: intermediate,
                phase: .idle,
                fileIO: updatedFileIO,
                liveConfig: intermediate.pendingConfig,
                fileConfig: intermediate.pendingConfig
            )

        default:
            throw ITFReplayError.unrecognizedTransition(
                traceName: traceName,
                stateIndex: intermediate.stateIndex,
                detail: "unexpected truncated begin action '\(beginAction.rawValue)'"
            )
        }
    }

    private static func executeSingleStepAction(
        traceName: String,
        action: AudioInputCoordinatorAction,
        prev: AudioInputCoordinatorModelState,
        curr: AudioInputCoordinatorModelState,
        coordinator: AudioInputCoordinator,
        liveBackend: MockCoordinatorLiveBackend,
        fileBackend: MockFilePlaybackBackend,
        recorder: ReplayLifecycleRecorder
    ) throws {
        func fail(_ field: String, expected: String, actual: String) throws -> Never {
            throw ITFReplayError.stateMismatch(
                traceName: traceName,
                stateIndex: curr.stateIndex,
                action: action.rawValue,
                field: field,
                expected: expected,
                actual: actual
            )
        }

        switch action {
        case .`init`:
            throw ITFReplayError.unknownAction(
                traceName: traceName,
                stateIndex: curr.stateIndex,
                action: "init (valid only at state 0)"
            )

        case .switchModeSame:
            coordinator.switchMode(to: coordinator.mode)
            let snap = recorder.snapshot()
            if !snap.events.isEmpty {
                try fail("lifecycleEvents", expected: "empty", actual: "\(snap.events)")
            }

        case .beginLoadAudioFileSuccess:
            _ = try coordinator.loadAudioFile(at: sampleTrackURL)

        case .loadAudioFileFailure:
            fileBackend.nextLoadError = .fileNotFound(fileName: "itf-missing.wav")
            var didThrow = false
            do {
                _ = try coordinator.loadAudioFile(at: missingTrackURL)
            } catch {
                didThrow = true
            }
            if !didThrow {
                try fail("loadAudioFile()", expected: "throw", actual: "succeeded")
            }

        case .stopLiveCapture:
            coordinator.stopLiveCapture()

        case .pauseFile:
            coordinator.pauseFile()

        case .stopFile:
            coordinator.stopFile()

        case .unloadFile:
            coordinator.unloadFile()

        case .stopAll:
            coordinator.stopAll()

        case .shutdown:
            coordinator.shutdown()

        case .updateDSPConfigInactiveReject:
            var didThrow = false
            do {
                try coordinator.updateDSPConfiguration(invalidDSPConfiguration)
            } catch {
                didThrow = true
            }
            if !didThrow {
                try fail("updateDSPConfiguration(invalid)", expected: "throw", actual: "succeeded")
            }

        case .inferredNoOp:
            coordinator.switchMode(to: coordinator.mode)
            let snap = recorder.snapshot()
            if !snap.events.isEmpty {
                try fail("lifecycleEvents", expected: "empty", actual: "\(snap.events)")
            }
            fileBackend.nextLoadError = .fileNotFound(fileName: "itf-missing.wav")
            var loadThrew = false
            do {
                _ = try coordinator.loadAudioFile(at: missingTrackURL)
            } catch {
                loadThrew = true
            }
            if !loadThrew {
                try fail("loadAudioFile()", expected: "throw", actual: "succeeded")
            }
            var updateThrew = false
            do {
                try coordinator.updateDSPConfiguration(invalidDSPConfiguration)
            } catch {
                updateThrew = true
            }
            if !updateThrew {
                try fail("updateDSPConfiguration(invalid)", expected: "throw", actual: "succeeded")
            }

        default:
            throw ITFReplayError.unrecognizedTransition(
                traceName: traceName,
                stateIndex: curr.stateIndex,
                detail: "unexpected standalone action '\(action.rawValue)' from phase '\(prev.phase.rawValue)'"
            )
        }
    }

    private static func verifyIntermediateState(
        traceName: String,
        action: AudioInputCoordinatorAction,
        prev: AudioInputCoordinatorModelState,
        curr: AudioInputCoordinatorModelState
    ) throws {
        func check(_ field: String, _ ok: Bool, expected: String, actual: String) throws {
            if !ok {
                throw ITFReplayError.stateMismatch(
                    traceName: traceName,
                    stateIndex: curr.stateIndex,
                    action: action.rawValue,
                    field: field,
                    expected: expected,
                    actual: actual
                )
            }
        }

        try check(
            "releaseOrderViolated",
            !curr.releaseOrderViolated,
            expected: "false",
            actual: "\(curr.releaseOrderViolated)"
        )
        try check("NoSimultaneousIO", !(curr.liveIO && curr.fileIO), expected: "false", actual: "true")

        switch action {
        case .beginSwitchToFile:
            try check(
                "phase", curr.phase == .switchTeardownLive, expected: "switchTeardownLive", actual: curr.phase.rawValue)
            try check("mode", curr.mode == .filePlayback, expected: "filePlayback", actual: curr.mode.rawValue)

        case .beginLoadAudioFileSuccess:
            try check(
                "phase", curr.phase == .switchTeardownLive, expected: "switchTeardownLive", actual: curr.phase.rawValue)
            try check("mode", curr.mode == .filePlayback, expected: "filePlayback", actual: curr.mode.rawValue)
            try check("fileLoaded", curr.fileLoaded, expected: "true", actual: "false")
            try check("fileIO", !curr.fileIO, expected: "false", actual: "true")
            try check("filePlaying", !curr.filePlaying, expected: "false", actual: "true")

        case .beginSwitchToLive:
            try check(
                "phase", curr.phase == .switchTeardownFile, expected: "switchTeardownFile", actual: curr.phase.rawValue)
            try check("mode", curr.mode == .liveCapture, expected: "liveCapture", actual: curr.mode.rawValue)

        case .beginStartLiveCapture:
            try check("phase", curr.phase == .startLive, expected: "startLive", actual: curr.phase.rawValue)
            try check("mode", curr.mode == .liveCapture, expected: "liveCapture", actual: curr.mode.rawValue)
            try check("fileIO", !curr.fileIO, expected: "false", actual: "true")
            try check("filePlaying", !curr.filePlaying, expected: "false", actual: "true")
            try check("liveIO", curr.liveIO == prev.liveIO, expected: "\(prev.liveIO)", actual: "\(curr.liveIO)")

        case .beginPlayFile:
            try check("phase", curr.phase == .playFile, expected: "playFile", actual: curr.phase.rawValue)
            try check("mode", curr.mode == .filePlayback, expected: "filePlayback", actual: curr.mode.rawValue)
            try check("liveIO", !curr.liveIO, expected: "false", actual: "true")
            try check("fileIO", curr.fileIO == prev.fileIO, expected: "\(prev.fileIO)", actual: "\(curr.fileIO)")
            try check(
                "filePlaying",
                curr.filePlaying == prev.filePlaying,
                expected: "\(prev.filePlaying)",
                actual: "\(curr.filePlaying)"
            )

        case .beginUpdateDSPConfig:
            let activeConfig = prev.mode == .liveCapture ? prev.liveConfig : prev.fileConfig
            let expectedNextConfig: DSPConfiguration = activeConfig == .standard ? .lowLatency : .standard
            try check("phase", curr.phase == .updateDSPActive, expected: "updateDSPActive", actual: curr.phase.rawValue)
            try check(
                "updatingMode", curr.updatingMode == prev.mode, expected: prev.mode.rawValue,
                actual: curr.updatingMode.rawValue)
            try check(
                "prevLiveConfig", curr.prevLiveConfig == prev.liveConfig, expected: "\(prev.liveConfig.fftSize)",
                actual: "\(curr.prevLiveConfig.fftSize)")
            try check(
                "prevFileConfig", curr.prevFileConfig == prev.fileConfig, expected: "\(prev.fileConfig.fftSize)",
                actual: "\(curr.prevFileConfig.fftSize)")
            try check(
                "pendingConfig", curr.pendingConfig == expectedNextConfig, expected: "\(expectedNextConfig.fftSize)",
                actual: "\(curr.pendingConfig.fftSize)")
            let expectedLive = prev.mode == .filePlayback ? expectedNextConfig : prev.liveConfig
            let expectedFile = prev.mode == .liveCapture ? expectedNextConfig : prev.fileConfig
            try check(
                "liveConfig", curr.liveConfig == expectedLive, expected: "\(expectedLive.fftSize)",
                actual: "\(curr.liveConfig.fftSize)")
            try check(
                "fileConfig", curr.fileConfig == expectedFile, expected: "\(expectedFile.fftSize)",
                actual: "\(curr.fileConfig.fftSize)")

        default:
            break
        }
    }

    private static func verifyIdleState(
        traceName: String,
        action: AudioInputCoordinatorAction,
        expected: AudioInputCoordinatorModelState,
        coordinator: AudioInputCoordinator,
        fileBackend: MockFilePlaybackBackend,
        liveHandlerSentinel: WeakSentinelBox,
        recorder: ReplayLifecycleRecorder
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

        if let violation = recorder.snapshot().violation {
            try fail("NoSimultaneousIO.lifecycle", expected: "no overlap", actual: violation)
        }

        if expected.phase != .idle {
            try fail("phase", expected: "idle", actual: expected.phase.rawValue)
        }
        if expected.releaseOrderViolated {
            try fail("ReleaseBeforeAcquire", expected: "false", actual: "true")
        }

        let actualMode = coordinator.mode
        let actualLiveIO = coordinator.liveEngine.state.isRunning
        let actualFileLoaded = coordinator.fileEngine.loadedFile != nil
        let actualFileIO = fileBackend.hasActivePlaybackGraph
        let actualFilePlaying = coordinator.fileEngine.state.isPlaying
        let actualLiveHandler = liveHandlerSentinel.value != nil
        let actualFileHandler = fileBackend.hasEventHandler
        let actualLiveConfig = coordinator.liveEngine.dspConfiguration
        let actualFileConfig = coordinator.fileEngine.dspConfiguration

        if actualMode != expected.mode {
            try fail("mode", expected: expected.mode.rawValue, actual: actualMode.rawValue)
        }
        if actualLiveIO != expected.liveIO {
            try fail("liveIO", expected: "\(expected.liveIO)", actual: "\(actualLiveIO)")
        }
        if actualFileLoaded != expected.fileLoaded {
            try fail("fileLoaded", expected: "\(expected.fileLoaded)", actual: "\(actualFileLoaded)")
        }
        if actualFileIO != expected.fileIO {
            try fail("fileIO", expected: "\(expected.fileIO)", actual: "\(actualFileIO)")
        }
        if actualFilePlaying != expected.filePlaying {
            try fail("filePlaying", expected: "\(expected.filePlaying)", actual: "\(actualFilePlaying)")
        }
        if actualLiveHandler != expected.liveHandler {
            try fail("liveHandler", expected: "\(expected.liveHandler)", actual: "\(actualLiveHandler)")
        }
        if actualFileHandler != expected.fileHandler {
            try fail("fileHandler", expected: "\(expected.fileHandler)", actual: "\(actualFileHandler)")
        }
        if actualLiveConfig != expected.liveConfig {
            try fail("liveConfig", expected: "\(expected.liveConfig.fftSize)", actual: "\(actualLiveConfig.fftSize)")
        }
        if actualFileConfig != expected.fileConfig {
            try fail("fileConfig", expected: "\(expected.fileConfig.fftSize)", actual: "\(actualFileConfig.fftSize)")
        }

        // Core Quint invariants checked on real state.
        if actualLiveIO && actualFileIO {
            try fail("NoSimultaneousIO", expected: "false", actual: "true")
        }
        if (actualLiveIO && actualMode != .liveCapture) || (actualFileIO && actualMode != .filePlayback) {
            try fail(
                "ModeMatchesActiveIO",
                expected: "active IO matches mode \(actualMode.rawValue)",
                actual: "liveIO=\(actualLiveIO), fileIO=\(actualFileIO)"
            )
        }
        if (actualFilePlaying && !actualFileIO) || (actualFileIO && !actualFileLoaded) {
            try fail(
                "FileStateConsistency",
                expected: "filePlaying -> fileIO -> fileLoaded",
                actual: "playing=\(actualFilePlaying), fileIO=\(actualFileIO), loaded=\(actualFileLoaded)"
            )
        }
        if expected.isShutdown
            && (actualLiveIO || actualFileIO || actualFilePlaying || actualFileLoaded || actualLiveHandler
                || actualFileHandler)
        {
            try fail(
                "NoResourcesAfterShutdown",
                expected: "all resources released and handlers cleared",
                actual: "liveIO=\(actualLiveIO), fileIO=\(actualFileIO), playing=\(actualFilePlaying), "
                    + "loaded=\(actualFileLoaded), liveHandler=\(actualLiveHandler), fileHandler=\(actualFileHandler)"
            )
        }
        if actualLiveConfig != actualFileConfig {
            try fail(
                "DSPConfigConsistent",
                expected: "liveConfig == fileConfig",
                actual: "live=\(actualLiveConfig.fftSize), file=\(actualFileConfig.fftSize)"
            )
        }
    }

    private static func resolveAction(
        traceName: String,
        prev: AudioInputCoordinatorModelState,
        curr: AudioInputCoordinatorModelState
    ) throws -> AudioInputCoordinatorAction {
        if let rawAction = curr.actionTaken {
            guard let parsed = AudioInputCoordinatorAction(rawValue: rawAction),
                parsed != .inferredNoOp
            else {
                throw ITFReplayError.unknownAction(
                    traceName: traceName,
                    stateIndex: curr.stateIndex,
                    action: rawAction
                )
            }
            return parsed
        }

        // Infer action from state delta for `quint test --out-itf` traces without `mbt::actionTaken`.
        if prev.phase == .idle {
            switch curr.phase {
            case .switchTeardownLive:
                let loadDelta =
                    !prev.fileLoaded || (prev.fileIO && !curr.fileIO) || (prev.filePlaying && !curr.filePlaying)
                return (curr.fileLoaded && loadDelta) ? .beginLoadAudioFileSuccess : .beginSwitchToFile
            case .switchTeardownFile:
                return .beginSwitchToLive
            case .startLive:
                return .beginStartLiveCapture
            case .playFile:
                return .beginPlayFile
            case .updateDSPActive:
                return .beginUpdateDSPConfig
            case .idle:
                if curr.isShutdown {
                    return .shutdown
                }
                if prev.fileIO && !curr.fileIO && curr.fileLoaded == prev.fileLoaded {
                    return .stopAll
                }
                if prev.liveIO && !curr.liveIO && !prev.fileIO {
                    return .stopLiveCapture
                }
                if prev.fileLoaded && !curr.fileLoaded {
                    return .unloadFile
                }
                if prev.filePlaying && !curr.filePlaying && curr.fileIO == prev.fileIO {
                    return .pauseFile
                }
                if !prev.fileLoaded && curr.fileLoaded && curr.mode == .filePlayback {
                    return .beginLoadAudioFileSuccess
                }
                if prev.hasEqualObservableVariables(to: curr) {
                    return .inferredNoOp
                }
            }
        } else if curr.phase == .idle {
            switch prev.phase {
            case .switchTeardownLive:
                return .finishSwitchTeardownLive
            case .switchTeardownFile:
                return .finishSwitchTeardownFile
            case .startLive:
                return curr.liveIO ? .finishStartLiveCaptureSuccess : .finishStartLiveCaptureFailure
            case .playFile:
                return curr.filePlaying ? .finishPlayFileSuccess : .finishPlayFileFailure
            case .updateDSPActive:
                if curr.liveConfig == prev.pendingConfig && curr.fileConfig == prev.pendingConfig {
                    return .finishUpdateDSPConfigSuccess
                }
                if curr.liveConfig == prev.prevLiveConfig && curr.fileConfig == prev.prevFileConfig {
                    return .finishUpdateDSPConfigFailRollback
                }
            case .idle:
                break
            }
        }

        throw ITFReplayError.unrecognizedTransition(
            traceName: traceName,
            stateIndex: curr.stateIndex,
            detail: "cannot infer action between state \(prev.stateIndex) and state \(curr.stateIndex)"
        )
    }
}

extension AudioInputCoordinatorModelState {
    fileprivate init(
        copying base: AudioInputCoordinatorModelState,
        phase: AudioInputCoordinatorPhase? = nil,
        liveIO: Bool? = nil,
        fileIO: Bool? = nil,
        filePlaying: Bool? = nil,
        liveConfig: DSPConfiguration? = nil,
        fileConfig: DSPConfiguration? = nil
    ) {
        self.stateIndex = base.stateIndex
        self.mode = base.mode
        self.phase = phase ?? base.phase
        self.liveIO = liveIO ?? base.liveIO
        self.fileLoaded = base.fileLoaded
        self.fileIO = fileIO ?? base.fileIO
        self.filePlaying = filePlaying ?? base.filePlaying
        self.liveHandler = base.liveHandler
        self.fileHandler = base.fileHandler
        self.liveConfig = liveConfig ?? base.liveConfig
        self.fileConfig = fileConfig ?? base.fileConfig
        self.prevLiveConfig = base.prevLiveConfig
        self.prevFileConfig = base.prevFileConfig
        self.pendingConfig = base.pendingConfig
        self.updatingMode = base.updatingMode
        self.isShutdown = base.isShutdown
        self.releaseOrderViolated = base.releaseOrderViolated
        self.actionTaken = base.actionTaken
    }
}

@Suite("AudioInputCoordinator ITF Replay Tests")
struct AudioInputCoordinatorITFReplayTests {
    private struct RawStateSpec {
        let mode: String
        let phase: String
        let liveIO: Bool
        let fileLoaded: Bool
        let fileIO: Bool
        let filePlaying: Bool
        var liveHandler: Bool = true
        var fileHandler: Bool = true
        var liveConfig: Int = 1
        var fileConfig: Int = 1
        var prevLiveConfig: Int = 1
        var prevFileConfig: Int = 1
        var pendingConfig: Int = 1
        var updatingMode: String = "liveCapture"
        var isShutdown: Bool = false
        var releaseOrderViolated: Bool = false
        let action: String?
    }

    private static func makeITFJSON(states: [RawStateSpec]) throws -> Data {
        func bigint(_ value: Int) -> [String: String] {
            ["#bigint": String(value)]
        }

        let prefix = "AudioInputCoordinator::AudioInputCoordinatorBase::"
        let encodedStates: [[String: Any]] = states.enumerated().map { index, state in
            var obj: [String: Any] = [
                "#meta": ["index": index],
                "\(prefix)mode": state.mode,
                "\(prefix)phase": state.phase,
                "\(prefix)liveIO": state.liveIO,
                "\(prefix)fileLoaded": state.fileLoaded,
                "\(prefix)fileIO": state.fileIO,
                "\(prefix)filePlaying": state.filePlaying,
                "\(prefix)liveHandler": state.liveHandler,
                "\(prefix)fileHandler": state.fileHandler,
                "\(prefix)liveConfig": bigint(state.liveConfig),
                "\(prefix)fileConfig": bigint(state.fileConfig),
                "\(prefix)prevLiveConfig": bigint(state.prevLiveConfig),
                "\(prefix)prevFileConfig": bigint(state.prevFileConfig),
                "\(prefix)pendingConfig": bigint(state.pendingConfig),
                "\(prefix)updatingMode": state.updatingMode,
                "\(prefix)isShutdown": state.isShutdown,
                "\(prefix)releaseOrderViolated": state.releaseOrderViolated,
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
                "source": "specs/quint/AudioInputCoordinator.qnt",
                "status": "ok",
            ],
            "vars": [],
            "states": encodedStates,
        ]
        return try JSONSerialization.data(withJSONObject: doc)
    }

    @Test("Replays embedded MBT ITF traces covering all AudioInputCoordinator actions")
    func replayEmbeddedMBTTracesCoversAllActions() throws {
        let mbtData = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "init"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "switchModeSame"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "updateDSPConfigInactiveReject"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "beginStartLiveCapture"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "finishStartLiveCaptureFailure"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "beginStartLiveCapture"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "finishStartLiveCaptureSuccess"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "loadAudioFileFailure"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "updateDSPActive", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 1, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "liveCapture", action: "beginUpdateDSPConfig"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 1, fileConfig: 1, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "liveCapture", action: "finishUpdateDSPConfigFailRollback"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "beginStartLiveCapture"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "finishStartLiveCaptureSuccess"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "stopLiveCapture"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "switchTeardownLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "beginSwitchToFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "finishSwitchTeardownLive"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "playFile", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "beginPlayFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "finishPlayFileFailure"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "beginLoadAudioFileSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "playFile", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "beginPlayFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: true, prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2,
                updatingMode: "liveCapture", action: "finishPlayFileSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "updateDSPActive", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: true, liveConfig: 2, fileConfig: 1, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "beginUpdateDSPConfig"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: true, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "finishUpdateDSPConfigSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "pauseFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "stopFile"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "switchTeardownFile", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "beginSwitchToLive"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "finishSwitchTeardownFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "switchTeardownLive", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "beginLoadAudioFileSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "finishSwitchTeardownLive"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "stopAll"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 2, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "filePlayback", action: "unloadFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveHandler: false, fileHandler: false, liveConfig: 2, fileConfig: 2,
                prevLiveConfig: 1, prevFileConfig: 1, pendingConfig: 2, updatingMode: "filePlayback",
                isShutdown: true, action: "shutdown"
            ),
        ])

        let trace = try ITFTrace.decode(data: mbtData, name: "embedded-coordinator-mbt.itf.json")
        let summary = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
        #expect(summary.stateCount == 31)
        #expect(AudioInputCoordinatorAction.fullMBTCoverage.isSubset(of: summary.executedActions))

        // Verify truncated traces ending in an intermediate phase also replay cleanly.
        let truncatedData = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "init"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "updateDSPActive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 1, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "liveCapture", action: "beginUpdateDSPConfig"
            ),
        ])
        let truncatedTrace = try ITFTrace.decode(data: truncatedData, name: "embedded-truncated.itf.json")
        let truncatedSummary = try AudioInputCoordinatorITFReplayer.replay(trace: truncatedTrace)
        #expect(truncatedSummary.stateCount == 2)
        #expect(truncatedSummary.executedActions.contains(.beginUpdateDSPConfig))
    }

    @Test("Replays embedded quint-test ITF traces without mbt::actionTaken metadata")
    func replayEmbeddedQuintTestTracesWithoutMBTMetadata() throws {
        let data = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "switchTeardownLive", liveIO: true, fileLoaded: true, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "playFile", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: true, action: nil
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "switchTeardownFile", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveHandler: false, fileHandler: false, isShutdown: true, action: nil
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveHandler: false, fileHandler: false, isShutdown: true, action: nil
            ),
        ])

        let trace = try ITFTrace.decode(data: data, name: "embedded-coordinator-test.itf.json")
        let summary = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
        #expect(summary.stateCount == 13)
        #expect(summary.executedActions.contains(.beginStartLiveCapture))
        #expect(summary.executedActions.contains(.finishStartLiveCaptureSuccess))
        #expect(summary.executedActions.contains(.inferredNoOp))
        #expect(summary.executedActions.contains(.beginLoadAudioFileSuccess))
        #expect(summary.executedActions.contains(.finishSwitchTeardownLive))
        #expect(summary.executedActions.contains(.beginPlayFile))
        #expect(summary.executedActions.contains(.finishPlayFileSuccess))
        #expect(summary.executedActions.contains(.pauseFile))
        #expect(summary.executedActions.contains(.beginSwitchToLive))
        #expect(summary.executedActions.contains(.finishSwitchTeardownFile))
        #expect(summary.executedActions.contains(.shutdown))
    }

    @Test("Detects start-before-release drift matching AudioInputCoordinatorBuggyStartOrder")
    func detectsStartBeforeReleaseDrift() throws {
        let data = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "init"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "switchTeardownLive", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: "beginLoadAudioFileSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: "finishSwitchTeardownLive"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "playFile", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: "beginPlayFile"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: true,
                filePlaying: true, action: "finishPlayFileSuccess"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: true, fileLoaded: true, fileIO: true,
                filePlaying: true, releaseOrderViolated: true, action: "beginStartLiveCapture"
            ),
        ])

        let trace = try ITFTrace.decode(data: data, name: "buggy-start-order.itf.json")
        let error = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, let stateIndex, let action, let field, _, _) = error else {
            Issue.record("Expected stateMismatch error, got \(String(describing: error))")
            return
        }
        #expect(stateIndex == 5)
        #expect(action == "beginStartLiveCapture")
        #expect(["releaseOrderViolated", "NoSimultaneousIO", "fileIO"].contains(field))
        #expect(error?.description.contains("buggy-start-order.itf.json") == true)
    }

    @Test("Detects missing DSP rollback drift matching AudioInputCoordinatorBuggyNoRollback")
    func detectsMissingDSPRollbackDrift() throws {
        let data = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "init"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "startLive", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "beginStartLiveCapture"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "finishStartLiveCaptureSuccess"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "updateDSPActive", liveIO: true, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 1, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "liveCapture", action: "beginUpdateDSPConfig"
            ),
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, liveConfig: 1, fileConfig: 2, prevLiveConfig: 1, prevFileConfig: 1,
                pendingConfig: 2, updatingMode: "liveCapture", action: "finishUpdateDSPConfigFailRollback"
            ),
        ])

        let trace = try ITFTrace.decode(data: data, name: "buggy-no-rollback.itf.json")
        let error = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, let stateIndex, let action, let field, _, _) = error else {
            Issue.record("Expected stateMismatch error, got \(String(describing: error))")
            return
        }
        #expect(stateIndex == 4)
        #expect(action == "finishUpdateDSPConfigFailRollback")
        #expect(field == "fileConfig")
        #expect(error?.description.contains("buggy-no-rollback.itf.json") == true)
    }

    @Test("Detects post-shutdown resource leak drift matching AudioInputCoordinatorBuggyShutdown")
    func detectsShutdownLeakDrift() throws {
        let data = try Self.makeITFJSON(states: [
            RawStateSpec(
                mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                filePlaying: false, action: "init"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "switchTeardownLive", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: "beginLoadAudioFileSuccess"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, action: "finishSwitchTeardownLive"
            ),
            RawStateSpec(
                mode: "filePlayback", phase: "idle", liveIO: false, fileLoaded: true, fileIO: false,
                filePlaying: false, liveHandler: false, fileHandler: false, isShutdown: true, action: "shutdown"
            ),
        ])

        let trace = try ITFTrace.decode(data: data, name: "buggy-shutdown-leak.itf.json")
        let error = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, let stateIndex, let action, let field, _, _) = error else {
            Issue.record("Expected stateMismatch error, got \(String(describing: error))")
            return
        }
        #expect(stateIndex == 3)
        #expect(action == "shutdown")
        #expect(field == "fileLoaded")
        #expect(error?.description.contains("buggy-shutdown-leak.itf.json") == true)
    }

    @Test("Rejects invalid mode/phase values, config codes, and unknown actions")
    func rejectsInvalidCoordinatorTraceValues() throws {
        let badMode = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    mode: "bogusMode", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                    filePlaying: false, action: "init"
                )
            ]),
            name: "bad-mode.itf.json"
        )
        let badModeError = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: badMode)
        }
        #expect(badModeError?.description.contains("mode") == true)

        let badPhase = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    mode: "liveCapture", phase: "bogusPhase", liveIO: false, fileLoaded: false, fileIO: false,
                    filePlaying: false, action: "init"
                )
            ]),
            name: "bad-phase.itf.json"
        )
        let badPhaseError = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: badPhase)
        }
        #expect(badPhaseError?.description.contains("phase") == true)

        let badConfig = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                    filePlaying: false, liveConfig: 99, action: "init"
                )
            ]),
            name: "bad-config.itf.json"
        )
        let badConfigError = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: badConfig)
        }
        #expect(badConfigError?.description.contains("liveConfig") == true)

        let unknownAction = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                    filePlaying: false, action: "init"
                ),
                RawStateSpec(
                    mode: "liveCapture", phase: "idle", liveIO: false, fileLoaded: false, fileIO: false,
                    filePlaying: false, action: "bogusAction"
                ),
            ]),
            name: "unknown-action.itf.json"
        )
        let unknownActionError = #expect(throws: ITFReplayError.self) {
            _ = try AudioInputCoordinatorITFReplayer.replay(trace: unknownAction)
        }
        #expect(unknownActionError?.description.contains("bogusAction") == true)
    }

    @Test(
        "Replays Quint-generated ITF traces from PHASLIT_QUINT_ITF_DIR against AudioInputCoordinator",
        .enabled(if: ITFExternalTraceEnvironment.isEnabled)
    )
    func replayExternalQuintITFTraces() throws {
        let traceURLs = try ITFExternalTraceEnvironment.loadTraceURLs(forTarget: "AudioInputCoordinator")

        #expect(!traceURLs.isEmpty)

        let traces = try traceURLs.map { traceURL in
            let data = try Data(contentsOf: traceURL)
            let trace = try ITFTrace.decode(data: data, name: traceURL.lastPathComponent)
            #expect(trace.states.count >= 2)
            return trace
        }

        var allActions = Set<AudioInputCoordinatorAction>()
        for _ in 0..<ITFExternalTraceEnvironment.replayIterations {
            for trace in traces {
                let summary = try AudioInputCoordinatorITFReplayer.replay(trace: trace)
                allActions.formUnion(summary.executedActions)
            }
        }

        if ITFExternalTraceEnvironment.expectsFullCoverage {
            let missing = AudioInputCoordinatorAction.fullMBTCoverage.subtracting(allActions)
            #expect(
                missing.isEmpty,
                "Missing expected MBT actions across external traces: \(missing.map(\.rawValue).sorted())"
            )
        }
    }
}
