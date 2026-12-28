import Foundation

/// Error thrown when decoding or replaying a Quint ITF (ADR-015) trace against a Swift implementation.
public enum ITFReplayError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidFormat(traceName: String, detail: String)
    case missingVariable(traceName: String, stateIndex: Int, variable: String)
    case ambiguousVariable(traceName: String, stateIndex: Int, variable: String, matches: [String])
    case typeMismatch(traceName: String, stateIndex: Int, variable: String, expected: String, actual: String)
    case unknownAction(traceName: String, stateIndex: Int, action: String)
    case unrecognizedTransition(traceName: String, stateIndex: Int, detail: String)
    case stateMismatch(
        traceName: String, stateIndex: Int, action: String, field: String, expected: String, actual: String)

    public var description: String {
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
public indirect enum ITFValue: Equatable, Sendable, Decodable {
    public struct MapEntry: Equatable, Sendable {
        public let key: ITFValue
        public let value: ITFValue

        public init(key: ITFValue, value: ITFValue) {
            self.key = key
            self.value = value
        }
    }

    case bool(Bool)
    case int(Int64)
    case string(String)
    case list([ITFValue])
    case set([ITFValue])
    case map([MapEntry])
    case tuple([ITFValue])
    case record([String: ITFValue])

    public init(from decoder: Decoder) throws {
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

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var intValue: Int? {
        guard case .int(let value) = self else { return nil }
        return Int(exactly: value)
    }

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var intSetValue: Set<Int>? {
        guard case .set(let elements) = self else { return nil }
        var result = Set<Int>()
        for element in elements {
            guard let parsed = element.intValue else { return nil }
            result.insert(parsed)
        }
        return result
    }

    public var intMapValue: [Int: Int]? {
        guard case .map(let entries) = self else { return nil }
        var result: [Int: Int] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let key = entry.key.intValue, let value = entry.value.intValue else { return nil }
            result[key] = value
        }
        return result
    }

    public var intBoolMapValue: [Int: Bool]? {
        guard case .map(let entries) = self else { return nil }
        var result: [Int: Bool] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let key = entry.key.intValue, let value = entry.value.boolValue else { return nil }
            result[key] = value
        }
        return result
    }

    public var kindDescription: String {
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
public struct ITFState: Sendable {
    public let index: Int
    public let values: [String: ITFValue]

    public init(index: Int, values: [String: ITFValue]) {
        self.index = index
        self.values = values
    }

    public var actionTaken: String? {
        values["mbt::actionTaken"]?.stringValue
    }

    public func value(forVariable name: String, traceName: String) throws -> ITFValue {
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

    public func intValue(forVariable name: String, traceName: String) throws -> Int {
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

    public func boolValue(forVariable name: String, traceName: String) throws -> Bool {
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

    public func stringValue(forVariable name: String, traceName: String) throws -> String {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.stringValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "string",
                actual: raw.kindDescription
            )
        }
        return parsed
    }

    public func intSetValue(forVariable name: String, traceName: String) throws -> Set<Int> {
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

    public func intMapValue(forVariable name: String, traceName: String) throws -> [Int: Int] {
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

    public func intBoolMapValue(forVariable name: String, traceName: String) throws -> [Int: Bool] {
        let raw = try value(forVariable: name, traceName: traceName)
        guard let parsed = raw.intBoolMapValue else {
            throw ITFReplayError.typeMismatch(
                traceName: traceName,
                stateIndex: index,
                variable: name,
                expected: "map<int, bool>",
                actual: raw.kindDescription
            )
        }
        return parsed
    }
}

/// Decoded ITF trace document.
public struct ITFTrace: Sendable {
    public let name: String
    public let states: [ITFState]

    public init(name: String, states: [ITFState]) {
        self.name = name
        self.states = states
    }

    public static func decode(data: Data, name: String) throws -> ITFTrace {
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

/// Environment helpers for external Quint-generated ITF trace replay suites.
public enum ITFExternalTraceEnvironment {
    public static let directoryEnvKey = "PHASLIT_QUINT_ITF_DIR"
    public static let expectFullCoverageEnvKey = "PHASLIT_QUINT_ITF_EXPECT_FULL_COVERAGE"
    public static let replayIterationsEnvKey = "PHASLIT_QUINT_ITF_REPLAY_ITERATIONS"

    public static var isEnabled: Bool {
        guard let raw = ProcessInfo.processInfo.environment[directoryEnvKey] else {
            return false
        }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static var expectsFullCoverage: Bool {
        ProcessInfo.processInfo.environment[expectFullCoverageEnvKey] == "1"
    }

    public static var replayIterations: Int {
        guard
            let raw = ProcessInfo.processInfo.environment[replayIterationsEnvKey]?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ),
            let parsed = Int(raw),
            parsed >= 1
        else {
            return 1
        }
        return parsed
    }

    public static func loadTraceURLs(forTarget targetName: String? = nil) throws -> [URL] {
        guard
            let raw = ProcessInfo.processInfo.environment[directoryEnvKey]?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ),
            !raw.isEmpty
        else {
            throw ITFReplayError.invalidFormat(
                traceName: directoryEnvKey,
                detail: "Environment variable '\(directoryEnvKey)' is not set or empty"
            )
        }
        let baseURL = URL(fileURLWithPath: raw, isDirectory: true)
        let dirURL: URL
        if let targetName, !targetName.isEmpty {
            let nestedURL = baseURL.appendingPathComponent(targetName, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: nestedURL.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            {
                dirURL = nestedURL
            } else {
                dirURL = baseURL
            }
        } else {
            dirURL = baseURL
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        return
            entries
            .filter { $0.lastPathComponent.hasSuffix(".itf.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
