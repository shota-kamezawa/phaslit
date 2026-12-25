import CPhaslitAtomics
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitLiveCapture

/// Error thrown when decoding or replaying a Quint ITF (ADR-015) trace against `LivePipelineSwapBox`.
private enum ITFReplayError: Error, CustomStringConvertible, Equatable {
    case invalidFormat(traceName: String, detail: String)
    case missingVariable(traceName: String, stateIndex: Int, variable: String)
    case ambiguousVariable(traceName: String, stateIndex: Int, variable: String, matches: [String])
    case typeMismatch(traceName: String, stateIndex: Int, variable: String, expected: String, actual: String)
    case unknownAction(traceName: String, stateIndex: Int, action: String)
    case unrecognizedTransition(traceName: String, stateIndex: Int, detail: String)
    case stateMismatch(
        traceName: String, stateIndex: Int, action: String, field: String, expected: String, actual: String)

    var description: String {
        switch self {
        case .invalidFormat(let traceName, let detail):
            return "[\(traceName)] Invalid ITF format: \(detail)"
        case .missingVariable(let traceName, let stateIndex, let variable):
            return "[\(traceName)] state[\(stateIndex)] missing variable '\(variable)'"
        case .ambiguousVariable(let traceName, let stateIndex, let variable, let matches):
            return "[\(traceName)] state[\(stateIndex)] ambiguous variable '\(variable)' matched \(matches)"
        case .typeMismatch(let traceName, let stateIndex, let variable, let expected, let actual):
            return "[\(traceName)] state[\(stateIndex)] variable '\(variable)' expected \(expected), got \(actual)"
        case .unknownAction(let traceName, let stateIndex, let action):
            return "[\(traceName)] state[\(stateIndex)] unknown action '\(action)'"
        case .unrecognizedTransition(let traceName, let stateIndex, let detail):
            return "[\(traceName)] state[\(stateIndex)] unrecognized transition: \(detail)"
        case .stateMismatch(let traceName, let stateIndex, let action, let field, let expected, let actual):
            return "[\(traceName)] state[\(stateIndex)] (\(action)) mismatch on \(field): "
                + "expected \(expected), got \(actual)"
        }
    }
}

/// Representation of a JSON value encoded in Apalache/Quint Informal Trace Format (ADR-015).
private indirect enum ITFValue: Equatable, Sendable, Decodable {
    struct MapEntry: Equatable, Sendable {
        let key: ITFValue
        let value: ITFValue
    }

    case bool(Bool)
    case int(Int64)
    case string(String)
    case list([ITFValue])
    case set([ITFValue])
    case map([MapEntry])
    case tuple([ITFValue])
    case record([String: ITFValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
            return
        }
        if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        if let listValue = try? container.decode([ITFValue].self) {
            self = .list(listValue)
            return
        }
        if let object = try? container.decode([String: ITFValue].self) {
            if object.count == 1, let (key, rawValue) = object.first {
                switch key {
                case "#bigint":
                    guard case .string(let digits) = rawValue, let parsed = Int64(digits) else {
                        throw DecodingError.dataCorruptedError(
                            in: container,
                            debugDescription: "Invalid ITF #bigint value: \(rawValue)"
                        )
                    }
                    self = .int(parsed)
                    return
                case "#set":
                    guard case .list(let elements) = rawValue else {
                        throw DecodingError.dataCorruptedError(
                            in: container,
                            debugDescription: "Invalid ITF #set value: \(rawValue)"
                        )
                    }
                    self = .set(elements)
                    return
                case "#map":
                    guard case .list(let pairs) = rawValue else {
                        throw DecodingError.dataCorruptedError(
                            in: container,
                            debugDescription: "Invalid ITF #map value: \(rawValue)"
                        )
                    }
                    var entries: [MapEntry] = []
                    entries.reserveCapacity(pairs.count)
                    for pair in pairs {
                        guard case .list(let items) = pair, items.count == 2 else {
                            throw DecodingError.dataCorruptedError(
                                in: container,
                                debugDescription: "Invalid ITF #map entry: \(pair)"
                            )
                        }
                        entries.append(MapEntry(key: items[0], value: items[1]))
                    }
                    self = .map(entries)
                    return
                case "#tup":
                    guard case .list(let elements) = rawValue else {
                        throw DecodingError.dataCorruptedError(
                            in: container,
                            debugDescription: "Invalid ITF #tup value: \(rawValue)"
                        )
                    }
                    self = .tuple(elements)
                    return
                default:
                    break
                }
            }
            self = .record(object)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported ITF JSON value"
        )
    }

    var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        guard case .int(let value) = self else { return nil }
        return Int(exactly: value)
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var intSetValue: Set<Int>? {
        guard case .set(let elements) = self else { return nil }
        var result = Set<Int>()
        for element in elements {
            guard let parsed = element.intValue else { return nil }
            result.insert(parsed)
        }
        return result
    }

    var intMapValue: [Int: Int]? {
        guard case .map(let entries) = self else { return nil }
        var result: [Int: Int] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let key = entry.key.intValue, let value = entry.value.intValue else { return nil }
            result[key] = value
        }
        return result
    }

    var kindDescription: String {
        switch self {
        case .bool: return "bool"
        case .int: return "int"
        case .string: return "string"
        case .list: return "list"
        case .set: return "set"
        case .map: return "map"
        case .tuple: return "tuple"
        case .record: return "record"
        }
    }
}

/// Decoded ITF state snapshot.
private struct ITFState: Sendable {
    let index: Int
    let values: [String: ITFValue]

    var actionTaken: String? {
        values["mbt::actionTaken"]?.stringValue
    }

    func value(forVariable name: String, traceName: String) throws -> ITFValue {
        if let exact = values[name] {
            return exact
        }
        let suffix = "::\(name)"
        let matches = values.keys.filter { $0.hasSuffix(suffix) }.sorted()
        if matches.isEmpty {
            throw ITFReplayError.missingVariable(traceName: traceName, stateIndex: index, variable: name)
        }
        if matches.count > 1 {
            throw ITFReplayError.ambiguousVariable(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                matches: matches
            )
        }
        guard let resolved = values[matches[0]] else {
            throw ITFReplayError.missingVariable(traceName: traceName, stateIndex: index, variable: name)
        }
        return resolved
    }

    func intValue(forVariable name: String, traceName: String) throws -> Int {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.intValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "int",
                actual: raw.kindDescription
            )
        }
        return parsed
    }

    func boolValue(forVariable name: String, traceName: String) throws -> Bool {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.boolValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "bool",
                actual: raw.kindDescription
            )
        }
        return parsed
    }

    func intSetValue(forVariable name: String, traceName: String) throws -> Set<Int> {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.intSetValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "set<int>",
                actual: raw.kindDescription
            )
        }
        return parsed
    }

    func intMapValue(forVariable name: String, traceName: String) throws -> [Int: Int] {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.intMapValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "map<int, int>",
                actual: raw.kindDescription
            )
        }
        return parsed
    }
}

/// Decoded ITF trace document.
private struct ITFTrace: Sendable {
    let name: String
    let states: [ITFState]

    static func decode(data: Data, name: String) throws -> ITFTrace {
        let rawObject = try JSONDecoder().decode([String: ITFValue].self, from: data)
        guard case .record(let meta) = rawObject["#meta"], meta["format"]?.stringValue == "ITF" else {
            throw ITFReplayError.invalidFormat(traceName: name, detail: "#meta.format must be 'ITF'")
        }
        guard case .list(let rawStates) = rawObject["states"], !rawStates.isEmpty else {
            throw ITFReplayError.invalidFormat(traceName: name, detail: "states must be a non-empty array")
        }

        var decodedStates: [ITFState] = []
        decodedStates.reserveCapacity(rawStates.count)
        for (position, rawState) in rawStates.enumerated() {
            guard case .record(var stateMap) = rawState else {
                throw ITFReplayError.invalidFormat(
                    traceName: name,
                    detail: "states[\(position)] must be a JSON object"
                )
            }
            guard case .record(let stateMeta)? = stateMap.removeValue(forKey: "#meta"),
                let stateIndex = stateMeta["index"]?.intValue
            else {
                throw ITFReplayError.invalidFormat(
                    traceName: name,
                    detail: "states[\(position)].#meta.index must be an integer"
                )
            }
            decodedStates.append(ITFState(index: stateIndex, values: stateMap))
        }
        return ITFTrace(name: name, states: decodedStates)
    }
}

/// Decoded model state corresponding to `specs/quint/LivePipelineSwapBox.qnt`.
private struct LivePipelineSwapModelState: Equatable, Sendable {
    let stateIndex: Int
    let currentGen: Int
    let currentPipeline: Int
    let publishedGen: Int
    let ackedGen: Int
    let audioActive: Int
    let observedGen: Int
    let retired: [Int: Int]
    let alive: Set<Int>
    let freed: Set<Int>
    let doubleFreed: Bool
    let audioRunning: Bool
    let isReleased: Bool
    let actionTaken: String?

    init(from state: ITFState, traceName: String) throws {
        self.stateIndex = state.index
        self.currentGen = try state.intValue(forVariable: "currentGen", traceName: traceName)
        self.currentPipeline = try state.intValue(forVariable: "currentPipeline", traceName: traceName)
        self.publishedGen = try state.intValue(forVariable: "publishedGen", traceName: traceName)
        self.ackedGen = try state.intValue(forVariable: "ackedGen", traceName: traceName)
        self.audioActive = try state.intValue(forVariable: "audioActive", traceName: traceName)
        self.observedGen = try state.intValue(forVariable: "observedGen", traceName: traceName)
        self.retired = try state.intMapValue(forVariable: "retired", traceName: traceName)
        self.alive = try state.intSetValue(forVariable: "alive", traceName: traceName)
        self.freed = try state.intSetValue(forVariable: "freed", traceName: traceName)
        self.doubleFreed = try state.boolValue(forVariable: "doubleFreed", traceName: traceName)
        self.audioRunning = try state.boolValue(forVariable: "audioRunning", traceName: traceName)
        self.isReleased = try state.boolValue(forVariable: "isReleased", traceName: traceName)
        self.actionTaken = state.actionTaken
    }
}

/// Actions defined by `LivePipelineSwapBoxBase` plus an inferred post-release idempotency step
/// for `quint test --out-itf` traces that omit `mbt::actionTaken`.
private enum LivePipelineSwapAction: String, Hashable, Sendable {
    case `init`
    case publish
    case publishAfterRelease
    case reclaimRetired
    case reclaimAfterRelease
    case audioAdopt
    case audioAcknowledge
    case stopAudio
    case releaseAllAfterAudioStopped
    case postReleaseIdempotency

    static let fullMBTCoverage: Set<LivePipelineSwapAction> = [
        .publish,
        .publishAfterRelease,
        .reclaimRetired,
        .reclaimAfterRelease,
        .audioAdopt,
        .audioAcknowledge,
        .stopAudio,
        .releaseAllAfterAudioStopped,
    ]
}

private final class WeakPipelineRef {
    weak var value: StereoSTFTPipeline?

    init(_ value: StereoSTFTPipeline) {
        self.value = value
    }
}

private struct ITFReplaySummary: Sendable {
    let executedActions: Set<LivePipelineSwapAction>
    let stateCount: Int
}

/// Replays Quint ITF traces directly against the real `LivePipelineSwapBox` and C11 atomic slot.
private enum LivePipelineSwapBoxITFReplayer {
    private static let sampleRate: Double = 48_000.0

    static func replay(trace: ITFTrace) throws -> ITFReplaySummary {
        let modelStates = try trace.states.map { try LivePipelineSwapModelState(from: $0, traceName: trace.name) }
        guard let initialState = modelStates.first else {
            throw ITFReplayError.invalidFormat(traceName: trace.name, detail: "trace contains no states")
        }
        if let action = initialState.actionTaken, action != LivePipelineSwapAction.`init`.rawValue {
            throw ITFReplayError.unknownAction(
                traceName: trace.name,
                stateIndex: initialState.stateIndex,
                action: action
            )
        }

        let (swapBox, initialWeak, initialLatency) = try makeSwapBox()
        defer { swapBox.releaseAllAfterAudioStopped() }

        var weakRefs: [Int: WeakPipelineRef] = [1: initialWeak]
        var expectedLatencyById: [Int: Int] = [1: initialLatency]
        var activePipeline = swapBox.initialUnmanagedPipeline
        var observedGeneration = LivePipelineSwapBox.initialGeneration
        var lastAdoptedPipelineId = 1
        var declickState = LivePipelineDeclickState(sampleRate: sampleRate)
        var everFreed = Set<Int>()
        var executedActions = Set<LivePipelineSwapAction>([.`init`])

        try verifyState(
            traceName: trace.name,
            action: .`init`,
            expected: initialState,
            swapBox: swapBox,
            weakRefs: weakRefs,
            expectedLatencyById: expectedLatencyById,
            activePipeline: activePipeline,
            observedGeneration: observedGeneration,
            lastAdoptedPipelineId: lastAdoptedPipelineId,
            everFreed: &everFreed
        )

        var index = 1
        while index < modelStates.count {
            let prev = modelStates[index - 1]
            let curr = modelStates[index]
            let action = try resolveAction(traceName: trace.name, prev: prev, curr: curr)

            if action == .audioAdopt, index + 1 < modelStates.count {
                let next = modelStates[index + 1]
                let nextAction = try resolveAction(traceName: trace.name, prev: curr, curr: next)
                if nextAction == .audioAcknowledge {
                    try verifyIntermediateAdoptState(
                        traceName: trace.name,
                        prev: prev,
                        adoptState: curr
                    )

                    let swapped = LivePipelineSwapBox.pollSwap(
                        slot: swapBox.slotPointer,
                        activePipeline: &activePipeline,
                        observedGeneration: &observedGeneration,
                        declickState: &declickState
                    )
                    guard swapped else {
                        throw ITFReplayError.stateMismatch(
                            traceName: trace.name,
                            stateIndex: next.stateIndex,
                            action: "audioAdopt+audioAcknowledge",
                            field: "pollSwap()",
                            expected: "true",
                            actual: "false"
                        )
                    }
                    lastAdoptedPipelineId = Int(observedGeneration)
                    executedActions.insert(.audioAdopt)
                    executedActions.insert(.audioAcknowledge)

                    try verifyState(
                        traceName: trace.name,
                        action: .audioAcknowledge,
                        expected: next,
                        swapBox: swapBox,
                        weakRefs: weakRefs,
                        expectedLatencyById: expectedLatencyById,
                        activePipeline: activePipeline,
                        observedGeneration: observedGeneration,
                        lastAdoptedPipelineId: lastAdoptedPipelineId,
                        everFreed: &everFreed
                    )
                    index += 2
                    continue
                }
            }

            switch action {
            case .`init`:
                throw ITFReplayError.unknownAction(
                    traceName: trace.name,
                    stateIndex: curr.stateIndex,
                    action: "init (valid only at state 0)"
                )

            case .publish:
                let nextId = prev.currentGen + 1
                let (returnedGen, weakRef, latency) = try createAndPublish(swapBox: swapBox, id: nextId)
                weakRefs[nextId] = weakRef
                expectedLatencyById[nextId] = latency
                if returnedGen != UInt64(curr.currentGen) {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "publish().returnedGeneration",
                        expected: "\(curr.currentGen)",
                        actual: "\(returnedGen)"
                    )
                }

            case .publishAfterRelease:
                let (returnedGen, tempWeak) = try publishAndExpectImmediateDeallocation(
                    swapBox: swapBox,
                    id: prev.currentGen + 1
                )
                if returnedGen != UInt64(curr.currentGen) {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "publish().returnedGeneration",
                        expected: "\(curr.currentGen)",
                        actual: "\(returnedGen)"
                    )
                }
                if tempWeak.value != nil {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "publishAfterRelease.tempRetained",
                        expected: "false",
                        actual: "true"
                    )
                }

            case .reclaimRetired:
                let reclaimed = swapBox.reclaimRetired()
                let expectedReclaimed = curr.freed.subtracting(prev.freed).count
                if reclaimed != expectedReclaimed {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "reclaimRetired()",
                        expected: "\(expectedReclaimed)",
                        actual: "\(reclaimed)"
                    )
                }

            case .reclaimAfterRelease:
                let reclaimed = swapBox.reclaimRetired()
                if reclaimed != 0 {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "reclaimRetired()",
                        expected: "0",
                        actual: "\(reclaimed)"
                    )
                }

            case .audioAdopt:
                var nextPointer: UInt = 0
                var nextGeneration: UInt64 = 0
                guard phaslit_atomic_pipeline_slot_try_load(swapBox.slotPointer, &nextPointer, &nextGeneration),
                    nextGeneration != observedGeneration,
                    let rawPointer = UnsafeMutableRawPointer(bitPattern: nextPointer)
                else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "try_load",
                        expected: "new generation != \(observedGeneration)",
                        actual: "gen=\(nextGeneration)"
                    )
                }
                let nextId = Int(nextGeneration)
                guard matchesPointer(id: nextId, pointer: rawPointer, weakRefs: weakRefs) else {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "try_load.pointer",
                        expected: "alive pipeline id \(nextId)",
                        actual: "pointer mismatch or freed"
                    )
                }
                activePipeline = Unmanaged<StereoSTFTPipeline>.fromOpaque(rawPointer)
                observedGeneration = nextGeneration
                lastAdoptedPipelineId = nextId

            case .audioAcknowledge:
                phaslit_atomic_pipeline_slot_acknowledge(swapBox.slotPointer, observedGeneration)
                activePipeline._withUnsafeGuaranteedRef { pipeline in
                    declickState.beginTransition(newPipelineLatencySamples: pipeline.latencySamples)
                }

            case .stopAudio:
                break

            case .releaseAllAfterAudioStopped:
                swapBox.releaseAllAfterAudioStopped()

            case .postReleaseIdempotency:
                swapBox.releaseAllAfterAudioStopped()
                let (returnedGen, tempWeak) = try publishAndExpectImmediateDeallocation(
                    swapBox: swapBox,
                    id: prev.currentGen + 1
                )
                if returnedGen != UInt64(curr.currentGen) {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "publish().returnedGeneration",
                        expected: "\(curr.currentGen)",
                        actual: "\(returnedGen)"
                    )
                }
                if tempWeak.value != nil {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "publishAfterRelease.tempRetained",
                        expected: "false",
                        actual: "true"
                    )
                }
                let reclaimed = swapBox.reclaimRetired()
                if reclaimed != 0 {
                    throw ITFReplayError.stateMismatch(
                        traceName: trace.name,
                        stateIndex: curr.stateIndex,
                        action: action.rawValue,
                        field: "reclaimRetired()",
                        expected: "0",
                        actual: "\(reclaimed)"
                    )
                }
            }

            executedActions.insert(action)
            try verifyState(
                traceName: trace.name,
                action: action,
                expected: curr,
                swapBox: swapBox,
                weakRefs: weakRefs,
                expectedLatencyById: expectedLatencyById,
                activePipeline: activePipeline,
                observedGeneration: observedGeneration,
                lastAdoptedPipelineId: lastAdoptedPipelineId,
                everFreed: &everFreed
            )
            index += 1
        }

        return ITFReplaySummary(executedActions: executedActions, stateCount: modelStates.count)
    }

    private static func configurationForGeneration(_ id: Int) -> DSPConfiguration {
        id.isMultiple(of: 2) ? .lowLatency : .standard
    }

    @inline(never)
    private static func makeSwapBox() throws -> (LivePipelineSwapBox, WeakPipelineRef, Int) {
        let initial = try StereoSTFTPipeline(configuration: configurationForGeneration(1), sampleRate: sampleRate)
        let box = LivePipelineSwapBox(initialPipeline: initial)
        return (box, WeakPipelineRef(initial), initial.latencySamples)
    }

    @inline(never)
    private static func createAndPublish(
        swapBox: LivePipelineSwapBox,
        id: Int
    ) throws -> (UInt64, WeakPipelineRef, Int) {
        let pipeline = try StereoSTFTPipeline(configuration: configurationForGeneration(id), sampleRate: sampleRate)
        let returnedGeneration = swapBox.publish(pipeline)
        return (returnedGeneration, WeakPipelineRef(pipeline), pipeline.latencySamples)
    }

    @inline(never)
    private static func publishAndExpectImmediateDeallocation(
        swapBox: LivePipelineSwapBox,
        id: Int
    ) throws -> (UInt64, WeakPipelineRef) {
        let temporary = try StereoSTFTPipeline(configuration: configurationForGeneration(id), sampleRate: sampleRate)
        let returnedGeneration = swapBox.publish(temporary)
        return (returnedGeneration, WeakPipelineRef(temporary))
    }

    private static func matchesPointer(
        id: Int,
        pointer: UnsafeMutableRawPointer,
        weakRefs: [Int: WeakPipelineRef]
    ) -> Bool {
        guard let pipeline = weakRefs[id]?.value else {
            return false
        }
        return Unmanaged.passUnretained(pipeline).toOpaque() == pointer
    }

    private static func resolveAction(
        traceName: String,
        prev: LivePipelineSwapModelState,
        curr: LivePipelineSwapModelState
    ) throws -> LivePipelineSwapAction {
        if let rawAction = curr.actionTaken {
            guard let parsed = LivePipelineSwapAction(rawValue: rawAction),
                parsed != .postReleaseIdempotency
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
        if !prev.isReleased && curr.currentGen == prev.currentGen + 1 {
            return .publish
        }
        if prev.audioRunning && !curr.audioRunning {
            return .stopAudio
        }
        if !prev.isReleased && curr.isReleased {
            return .releaseAllAfterAudioStopped
        }
        if prev.audioRunning && curr.observedGen != prev.observedGen && curr.ackedGen == prev.ackedGen {
            return .audioAdopt
        }
        if prev.audioRunning && curr.ackedGen != prev.ackedGen {
            return .audioAcknowledge
        }
        if prev.isReleased && curr.isReleased
            && prev.currentGen == curr.currentGen
            && prev.observedGen == curr.observedGen
            && prev.ackedGen == curr.ackedGen
            && prev.audioRunning == curr.audioRunning
        {
            return .postReleaseIdempotency
        }
        if !prev.isReleased && !curr.isReleased
            && curr.currentGen == prev.currentGen
            && curr.observedGen == prev.observedGen
            && curr.ackedGen == prev.ackedGen
            && curr.audioRunning == prev.audioRunning
        {
            return .reclaimRetired
        }

        throw ITFReplayError.unrecognizedTransition(
            traceName: traceName,
            stateIndex: curr.stateIndex,
            detail: "cannot infer action between state \(prev.stateIndex) and state \(curr.stateIndex)"
        )
    }

    private static func verifyIntermediateAdoptState(
        traceName: String,
        prev: LivePipelineSwapModelState,
        adoptState: LivePipelineSwapModelState
    ) throws {
        let actionName = LivePipelineSwapAction.audioAdopt.rawValue
        let checks: [(String, Bool, String, String)] = [
            ("audioRunning", adoptState.audioRunning && prev.audioRunning, "true", "\(adoptState.audioRunning)"),
            (
                "observedGen", adoptState.observedGen == prev.publishedGen, "\(prev.publishedGen)",
                "\(adoptState.observedGen)"
            ),
            (
                "audioActive", adoptState.audioActive == prev.publishedGen, "\(prev.publishedGen)",
                "\(adoptState.audioActive)"
            ),
            ("ackedGen", adoptState.ackedGen == prev.ackedGen, "\(prev.ackedGen)", "\(adoptState.ackedGen)"),
            ("currentGen", adoptState.currentGen == prev.currentGen, "\(prev.currentGen)", "\(adoptState.currentGen)"),
            (
                "currentPipeline",
                adoptState.currentPipeline == prev.currentPipeline,
                "\(prev.currentPipeline)",
                "\(adoptState.currentPipeline)"
            ),
            (
                "publishedGen", adoptState.publishedGen == prev.publishedGen, "\(prev.publishedGen)",
                "\(adoptState.publishedGen)"
            ),
            ("retired", adoptState.retired == prev.retired, "\(prev.retired)", "\(adoptState.retired)"),
            ("alive", adoptState.alive == prev.alive, "\(prev.alive.sorted())", "\(adoptState.alive.sorted())"),
            ("freed", adoptState.freed == prev.freed, "\(prev.freed.sorted())", "\(adoptState.freed.sorted())"),
            (
                "doubleFreed", adoptState.doubleFreed == prev.doubleFreed, "\(prev.doubleFreed)",
                "\(adoptState.doubleFreed)"
            ),
            ("isReleased", adoptState.isReleased == prev.isReleased, "\(prev.isReleased)", "\(adoptState.isReleased)"),
        ]
        for (field, ok, expected, actual) in checks where !ok {
            throw ITFReplayError.stateMismatch(
                traceName: traceName,
                stateIndex: adoptState.stateIndex,
                action: actionName,
                field: field,
                expected: expected,
                actual: actual
            )
        }
    }

    private static func verifyState(
        traceName: String,
        action: LivePipelineSwapAction,
        expected: LivePipelineSwapModelState,
        swapBox: LivePipelineSwapBox,
        weakRefs: [Int: WeakPipelineRef],
        expectedLatencyById: [Int: Int],
        activePipeline: Unmanaged<StereoSTFTPipeline>,
        observedGeneration: UInt64,
        lastAdoptedPipelineId: Int,
        everFreed: inout Set<Int>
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

        // Control and atomic slot metadata checks.
        let actualCurrentGen = swapBox.currentGeneration
        if actualCurrentGen != UInt64(expected.currentGen) {
            try fail("currentGen", expected: "\(expected.currentGen)", actual: "\(actualCurrentGen)")
        }

        let actualAckedGen = swapBox.acknowledgedGeneration
        if actualAckedGen != UInt64(expected.ackedGen) {
            try fail("ackedGen", expected: "\(expected.ackedGen)", actual: "\(actualAckedGen)")
        }

        if observedGeneration != UInt64(expected.observedGen) {
            try fail("observedGen", expected: "\(expected.observedGen)", actual: "\(observedGeneration)")
        }

        var loadedPointer: UInt = 0
        var loadedGeneration: UInt64 = 0
        guard phaslit_atomic_pipeline_slot_try_load(swapBox.slotPointer, &loadedPointer, &loadedGeneration) else {
            try fail("publishedGen", expected: "\(expected.publishedGen)", actual: "try_load returned false")
        }
        if loadedGeneration != UInt64(expected.publishedGen) {
            try fail("publishedGen", expected: "\(expected.publishedGen)", actual: "\(loadedGeneration)")
        }

        let actualRetiredCount = swapBox.retiredCount
        if actualRetiredCount != expected.retired.count {
            try fail("retiredCount", expected: "\(expected.retired.count)", actual: "\(actualRetiredCount)")
        }

        if lastAdoptedPipelineId != expected.audioActive {
            try fail("audioActive", expected: "\(expected.audioActive)", actual: "\(lastAdoptedPipelineId)")
        }

        // Lifetime tracking via weak references (no raw pointer reverse lookup).
        var actualAlive = Set<Int>()
        var actualFreed = Set<Int>()
        for (id, ref) in weakRefs {
            if ref.value != nil {
                actualAlive.insert(id)
            } else {
                actualFreed.insert(id)
            }
        }

        if actualAlive != expected.alive {
            try fail("alive", expected: "\(expected.alive.sorted())", actual: "\(actualAlive.sorted())")
        }
        if actualFreed != expected.freed {
            try fail("freed", expected: "\(expected.freed.sorted())", actual: "\(actualFreed.sorted())")
        }

        // NoDoubleFree invariant.
        if expected.doubleFreed {
            try fail("NoDoubleFree.doubleFreed", expected: "false", actual: "true")
        }
        if !everFreed.isDisjoint(with: actualAlive) {
            try fail(
                "NoDoubleFree.resurrected",
                expected: "empty",
                actual: "\(everFreed.intersection(actualAlive).sorted())"
            )
        }
        if !actualAlive.isDisjoint(with: actualFreed) {
            try fail(
                "NoDoubleFree.overlap",
                expected: "empty",
                actual: "\(actualAlive.intersection(actualFreed).sorted())"
            )
        }
        everFreed.formUnion(actualFreed)

        // ProtocolConsistency invariant.
        let protocolConsistent =
            expected.ackedGen <= expected.observedGen
            && expected.observedGen <= expected.publishedGen
            && expected.publishedGen <= expected.currentGen
            && (expected.isReleased || expected.currentPipeline == expected.currentGen)
        if !protocolConsistent {
            try fail(
                "ProtocolConsistency",
                expected: "acked<=observed<=published<=current and currentPipeline==currentGen when active",
                actual: "acked=\(expected.ackedGen), obs=\(expected.observedGen), "
                    + "pub=\(expected.publishedGen), cur=\(expected.currentGen), pipe=\(expected.currentPipeline)"
            )
        }

        // PublishedAlive and retired/current ownership checks.
        if expected.isReleased {
            if expected.currentPipeline != 0 {
                try fail("NoLeakAfterStop.currentPipeline", expected: "0", actual: "\(expected.currentPipeline)")
            }
            if !expected.retired.isEmpty {
                try fail("NoLeakAfterStop.retired", expected: "empty", actual: "\(expected.retired)")
            }
            if !actualAlive.isEmpty {
                try fail("NoLeakAfterStop.alive", expected: "empty", actual: "\(actualAlive.sorted())")
            }
        } else {
            if !actualAlive.contains(expected.currentPipeline) {
                try fail(
                    "currentPipeline.alive",
                    expected: "\(expected.currentPipeline) in alive",
                    actual: "alive=\(actualAlive.sorted())"
                )
            }
            let retiredIds = Set(expected.retired.keys)
            if !retiredIds.isSubset(of: actualAlive) || retiredIds.contains(expected.currentPipeline) {
                try fail(
                    "retired.ownership",
                    expected: "subset of alive excluding currentPipeline(\(expected.currentPipeline))",
                    actual: "retired=\(retiredIds.sorted()), alive=\(actualAlive.sorted())"
                )
            }
            guard let rawPublishedPtr = UnsafeMutableRawPointer(bitPattern: loadedPointer),
                matchesPointer(id: expected.publishedGen, pointer: rawPublishedPtr, weakRefs: weakRefs)
            else {
                try fail(
                    "PublishedAlive",
                    expected: "slot pointer matches alive pipeline \(expected.publishedGen)",
                    actual: "mismatch or freed"
                )
            }
        }

        // NoUseAfterFree invariant: dereference activePipeline strictly while audioRunning is true.
        if expected.audioRunning {
            guard actualAlive.contains(expected.audioActive),
                matchesPointer(id: expected.audioActive, pointer: activePipeline.toOpaque(), weakRefs: weakRefs)
            else {
                try fail(
                    "NoUseAfterFree",
                    expected: "activePipeline matches alive pipeline \(expected.audioActive)",
                    actual: "alive=\(actualAlive.sorted())"
                )
            }
            if let expectedLatency = expectedLatencyById[expected.audioActive] {
                let actualLatency = activePipeline._withUnsafeGuaranteedRef { $0.latencySamples }
                if actualLatency != expectedLatency {
                    try fail(
                        "NoUseAfterFree.latencySamples",
                        expected: "\(expectedLatency)",
                        actual: "\(actualLatency)"
                    )
                }
            }
        }
    }
}

@Suite("LivePipelineSwap ITF Replay Tests")
struct LivePipelineSwapITFReplayTests {
    private static let externalDirEnvKey = "PHASLIT_QUINT_ITF_DIR"
    private static let expectFullCoverageEnvKey = "PHASLIT_QUINT_ITF_EXPECT_FULL_COVERAGE"

    private static var isExternalTraceReplayEnabled: Bool {
        guard let raw = ProcessInfo.processInfo.environment[externalDirEnvKey] else {
            return false
        }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct RawStateSpec {
        let currentGen: Int
        let currentPipeline: Int
        let publishedGen: Int
        let ackedGen: Int
        let audioActive: Int
        let observedGen: Int
        let retired: [Int: Int]
        let alive: [Int]
        let freed: [Int]
        let doubleFreed: Bool = false
        let audioRunning: Bool
        let isReleased: Bool
        let action: String?
    }

    private static func makeITFJSON(states: [RawStateSpec]) throws -> Data {
        func bigint(_ value: Int) -> [String: String] {
            ["#bigint": String(value)]
        }

        let encodedStates: [[String: Any]] = states.enumerated().map { index, state in
            var obj: [String: Any] = [
                "#meta": ["index": index],
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::currentGen": bigint(state.currentGen),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::currentPipeline": bigint(state.currentPipeline),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::publishedGen": bigint(state.publishedGen),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::ackedGen": bigint(state.ackedGen),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::audioActive": bigint(state.audioActive),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::observedGen": bigint(state.observedGen),
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::retired": [
                    "#map": state.retired.sorted(by: { $0.key < $1.key }).map { [bigint($0.key), bigint($0.value)] }
                ],
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::alive": [
                    "#set": state.alive.sorted().map { bigint($0) }
                ],
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::freed": [
                    "#set": state.freed.sorted().map { bigint($0) }
                ],
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::doubleFreed": state.doubleFreed,
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::audioRunning": state.audioRunning,
                "LivePipelineSwapBox::LivePipelineSwapBoxBase::isReleased": state.isReleased,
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
                "source": "specs/quint/LivePipelineSwapBox.qnt",
                "status": "ok",
            ],
            "vars": [],
            "states": encodedStates,
        ]
        return try JSONSerialization.data(withJSONObject: doc)
    }

    @Test("Replays embedded MBT ITF traces covering all LivePipelineSwapBox actions")
    func replayEmbeddedMBTTracesMatchesLivePipelineSwapBox() throws {
        // Covers consecutive publish, coalesced pollSwap (adopt+ack pair), interleaved publish/reclaim
        // between adopt and acknowledge, auto-reclaim on publish, stopAudio, release, and post-release guards.
        let mbtData = try Self.makeITFJSON(states: [
            RawStateSpec(
                currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: "publish"
            ),
            RawStateSpec(
                currentGen: 3, currentPipeline: 3, publishedGen: 3, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [1: 2, 2: 3], alive: [1, 2, 3], freed: [], audioRunning: true, isReleased: false,
                action: "publish"
            ),
            RawStateSpec(
                currentGen: 3, currentPipeline: 3, publishedGen: 3, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [1: 2, 2: 3], alive: [1, 2, 3], freed: [], audioRunning: true, isReleased: false,
                action: "reclaimRetired"
            ),
            // Paired audioAdopt + audioAcknowledge exercises LivePipelineSwapBox.pollSwap directly.
            RawStateSpec(
                currentGen: 3, currentPipeline: 3, publishedGen: 3, ackedGen: 1, audioActive: 3, observedGen: 3,
                retired: [1: 2, 2: 3], alive: [1, 2, 3], freed: [], audioRunning: true, isReleased: false,
                action: "audioAdopt"
            ),
            RawStateSpec(
                currentGen: 3, currentPipeline: 3, publishedGen: 3, ackedGen: 3, audioActive: 3, observedGen: 3,
                retired: [1: 2, 2: 3], alive: [1, 2, 3], freed: [], audioRunning: true, isReleased: false,
                action: "audioAcknowledge"
            ),
            // Publishing gen 4 automatically reclaims generations 1 and 2.
            RawStateSpec(
                currentGen: 4, currentPipeline: 4, publishedGen: 4, ackedGen: 3, audioActive: 3, observedGen: 3,
                retired: [3: 4], alive: [3, 4], freed: [1, 2], audioRunning: true, isReleased: false,
                action: "publish"
            ),
            // Interleaved publish + reclaim between standalone audioAdopt and audioAcknowledge.
            RawStateSpec(
                currentGen: 4, currentPipeline: 4, publishedGen: 4, ackedGen: 3, audioActive: 4, observedGen: 4,
                retired: [3: 4], alive: [3, 4], freed: [1, 2], audioRunning: true, isReleased: false,
                action: "audioAdopt"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 5, publishedGen: 5, ackedGen: 3, audioActive: 4, observedGen: 4,
                retired: [3: 4, 4: 5], alive: [3, 4, 5], freed: [1, 2], audioRunning: true, isReleased: false,
                action: "publish"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 5, publishedGen: 5, ackedGen: 3, audioActive: 4, observedGen: 4,
                retired: [3: 4, 4: 5], alive: [3, 4, 5], freed: [1, 2], audioRunning: true, isReleased: false,
                action: "reclaimRetired"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 5, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [3: 4, 4: 5], alive: [3, 4, 5], freed: [1, 2], audioRunning: true, isReleased: false,
                action: "audioAcknowledge"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 5, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [4: 5], alive: [4, 5], freed: [1, 2, 3], audioRunning: true, isReleased: false,
                action: "reclaimRetired"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 5, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [4: 5], alive: [4, 5], freed: [1, 2, 3], audioRunning: false, isReleased: false,
                action: "stopAudio"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 0, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [:], alive: [], freed: [1, 2, 3, 4, 5], audioRunning: false, isReleased: true,
                action: "releaseAllAfterAudioStopped"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 0, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [:], alive: [], freed: [1, 2, 3, 4, 5], audioRunning: false, isReleased: true,
                action: "publishAfterRelease"
            ),
            RawStateSpec(
                currentGen: 5, currentPipeline: 0, publishedGen: 5, ackedGen: 4, audioActive: 4, observedGen: 4,
                retired: [:], alive: [], freed: [1, 2, 3, 4, 5], audioRunning: false, isReleased: true,
                action: "reclaimAfterRelease"
            ),
        ])

        let trace = try ITFTrace.decode(data: mbtData, name: "embedded-mbt.itf.json")
        let summary = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
        #expect(summary.stateCount == 16)
        #expect(LivePipelineSwapAction.fullMBTCoverage.isSubset(of: summary.executedActions))
    }

    @Test("Replays embedded quint-test ITF traces without mbt::actionTaken metadata")
    func replayEmbeddedQuintTestTracesWithoutMBTMetadata() throws {
        let testTraceData = try Self.makeITFJSON(states: [
            RawStateSpec(
                currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 2, observedGen: 2,
                retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 2, audioActive: 2, observedGen: 2,
                retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 2, audioActive: 2, observedGen: 2,
                retired: [:], alive: [2], freed: [1], audioRunning: true, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 2, audioActive: 2, observedGen: 2,
                retired: [:], alive: [2], freed: [1], audioRunning: false, isReleased: false, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 0, publishedGen: 2, ackedGen: 2, audioActive: 2, observedGen: 2,
                retired: [:], alive: [], freed: [1, 2], audioRunning: false, isReleased: true, action: nil
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 0, publishedGen: 2, ackedGen: 2, audioActive: 2, observedGen: 2,
                retired: [:], alive: [], freed: [1, 2], audioRunning: false, isReleased: true, action: nil
            ),
        ])

        let trace = try ITFTrace.decode(data: testTraceData, name: "embedded-quint-test.itf.json")
        let summary = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
        #expect(summary.stateCount == 8)
        #expect(summary.executedActions.contains(.publish))
        #expect(summary.executedActions.contains(.audioAdopt))
        #expect(summary.executedActions.contains(.audioAcknowledge))
        #expect(summary.executedActions.contains(.reclaimRetired))
        #expect(summary.executedActions.contains(.stopAudio))
        #expect(summary.executedActions.contains(.releaseAllAfterAudioStopped))
        #expect(summary.executedActions.contains(.postReleaseIdempotency))
    }

    @Test("Detects premature reclamation drift matching LivePipelineSwapBoxBuggyReclaim")
    func replayDetectsPrematureReclamationDrift() throws {
        // Mirrors the buggy spec where publish() reclaims gen 1 using publishedGen instead of ackedGen.
        let buggyTraceData = try Self.makeITFJSON(states: [
            RawStateSpec(
                currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
            ),
            RawStateSpec(
                currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [2], freed: [1], audioRunning: true, isReleased: false, action: "publish"
            ),
        ])

        let trace = try ITFTrace.decode(data: buggyTraceData, name: "buggy-reclaim.itf.json")
        let error = #expect(throws: ITFReplayError.self) {
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
        }
        guard case .stateMismatch(_, let stateIndex, let action, let field, _, _) = error else {
            Issue.record("Expected stateMismatch error, got \(String(describing: error))")
            return
        }
        #expect(stateIndex == 1)
        #expect(action == "publish")
        #expect(["retiredCount", "alive", "freed"].contains(field))
        #expect(error?.description.contains("buggy-reclaim.itf.json") == true)
    }

    @Test("Detects generation, audioActive, and post-release leak drift")
    func replayDetectsGenerationAndLifecycleDrift() throws {
        let wrongGenTrace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
                ),
                RawStateSpec(
                    currentGen: 3, currentPipeline: 3, publishedGen: 3, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: "publish"
                ),
            ]),
            name: "wrong-gen.itf.json"
        )
        let wrongGenError = #expect(throws: ITFReplayError.self) {
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: wrongGenTrace)
        }
        #expect(wrongGenError?.description.contains("publish().returnedGeneration") == true)

        let wrongActiveTrace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
                ),
                RawStateSpec(
                    currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false, action: "publish"
                ),
                RawStateSpec(
                    currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 1, audioActive: 1, observedGen: 2,
                    retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false,
                    action: "audioAdopt"
                ),
                RawStateSpec(
                    currentGen: 2, currentPipeline: 2, publishedGen: 2, ackedGen: 2, audioActive: 1, observedGen: 2,
                    retired: [1: 2], alive: [1, 2], freed: [], audioRunning: true, isReleased: false,
                    action: "audioAcknowledge"
                ),
            ]),
            name: "wrong-active.itf.json"
        )
        let wrongActiveError = #expect(throws: ITFReplayError.self) {
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: wrongActiveTrace)
        }
        #expect(wrongActiveError?.description.contains("audioActive") == true)

        let postReleaseLeakTrace = try ITFTrace.decode(
            data: try Self.makeITFJSON(states: [
                RawStateSpec(
                    currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
                ),
                RawStateSpec(
                    currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [:], alive: [1], freed: [], audioRunning: false, isReleased: false, action: "stopAudio"
                ),
                RawStateSpec(
                    currentGen: 1, currentPipeline: 0, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                    retired: [:], alive: [1], freed: [], audioRunning: false, isReleased: true,
                    action: "releaseAllAfterAudioStopped"
                ),
            ]),
            name: "post-release-leak.itf.json"
        )
        let leakError = #expect(throws: ITFReplayError.self) {
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: postReleaseLeakTrace)
        }
        #expect(leakError?.description.contains("alive") == true)
    }

    @Test("Rejects malformed ITF payloads, missing variables, invalid bigints, and unknown actions")
    func decoderRejectsMalformedITFPayloads() throws {
        let badFormat = Data(##"{"#meta":{"format":"OTHER"},"states":[]}"##.utf8)
        let badFormatError = #expect(throws: ITFReplayError.self) {
            _ = try ITFTrace.decode(data: badFormat, name: "bad-format.itf.json")
        }
        #expect(badFormatError?.description.contains("format") == true)

        let emptyStates = Data(##"{"#meta":{"format":"ITF"},"states":[]}"##.utf8)
        let emptyStatesError = #expect(throws: ITFReplayError.self) {
            _ = try ITFTrace.decode(data: emptyStates, name: "empty-states.itf.json")
        }
        #expect(emptyStatesError?.description.contains("non-empty") == true)

        let missingVar = Data(##"{"#meta":{"format":"ITF"},"states":[{"#meta":{"index":0}}]}"##.utf8)
        let missingVarError = #expect(throws: ITFReplayError.self) {
            let trace = try ITFTrace.decode(data: missingVar, name: "missing-var.itf.json")
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
        }
        #expect(missingVarError?.description.contains("currentGen") == true)

        let badBigInt = Data(
            ##"{"#meta":{"format":"ITF"},"states":[{"#meta":{"index":0},"x":{"#bigint":"not-a-number"}}]}"##.utf8
        )
        #expect(throws: DecodingError.self) {
            _ = try ITFTrace.decode(data: badBigInt, name: "bad-bigint.itf.json")
        }

        let unknownActionData = try Self.makeITFJSON(states: [
            RawStateSpec(
                currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "init"
            ),
            RawStateSpec(
                currentGen: 1, currentPipeline: 1, publishedGen: 1, ackedGen: 1, audioActive: 1, observedGen: 1,
                retired: [:], alive: [1], freed: [], audioRunning: true, isReleased: false, action: "bogusAction"
            ),
        ])
        let unknownActionError = #expect(throws: ITFReplayError.self) {
            let trace = try ITFTrace.decode(data: unknownActionData, name: "unknown-action.itf.json")
            _ = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
        }
        #expect(unknownActionError?.description.contains("bogusAction") == true)
    }

    @Test(
        "Replays Quint-generated ITF traces from PHASLIT_QUINT_ITF_DIR against LivePipelineSwapBox",
        .enabled(if: Self.isExternalTraceReplayEnabled)
    )
    func replayExternalQuintITFTraces() throws {
        let env = ProcessInfo.processInfo.environment
        let dirPath = try #require(env[Self.externalDirEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines))
        let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let traceURLs =
            entries
            .filter { $0.lastPathComponent.hasSuffix(".itf.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        #expect(!traceURLs.isEmpty)

        var allActions = Set<LivePipelineSwapAction>()
        for traceURL in traceURLs {
            let data = try Data(contentsOf: traceURL)
            let trace = try ITFTrace.decode(data: data, name: traceURL.lastPathComponent)
            #expect(trace.states.count >= 2)
            let summary = try LivePipelineSwapBoxITFReplayer.replay(trace: trace)
            allActions.formUnion(summary.executedActions)
        }

        if env[Self.expectFullCoverageEnvKey] == "1" {
            let missing = LivePipelineSwapAction.fullMBTCoverage.subtracting(allActions)
            #expect(
                missing.isEmpty,
                "Missing expected MBT actions across external traces: \(missing.map(\.rawValue).sorted())"
            )
        }
    }
}
