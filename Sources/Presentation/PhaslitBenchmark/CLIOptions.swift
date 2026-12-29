import Foundation
import PhaslitDSP

/// Time range in seconds for partial offline audio analysis.
struct SectionRange: Equatable, Sendable {
    let startSeconds: Double
    let endSeconds: Double?

    /// Parses `<start>-<end>`, `<start>-`, or `-<end>` in non-negative seconds.
    static func parse(_ rawValue: String) throws -> SectionRange {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw CLIParseError.invalidSection(rawValue)
        }

        let startPart = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let endPart = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !startPart.isEmpty || !endPart.isEmpty else {
            throw CLIParseError.invalidSection(rawValue)
        }

        let startSeconds: Double
        if startPart.isEmpty {
            startSeconds = 0.0
        } else {
            guard let parsedStart = Double(startPart), parsedStart.isFinite, parsedStart >= 0.0 else {
                throw CLIParseError.invalidSection(rawValue)
            }
            startSeconds = parsedStart
        }

        let endSeconds: Double?
        if endPart.isEmpty {
            endSeconds = nil
        } else {
            guard let parsedEnd = Double(endPart), parsedEnd.isFinite, parsedEnd > startSeconds else {
                throw CLIParseError.invalidSection(rawValue)
            }
            endSeconds = parsedEnd
        }

        return SectionRange(startSeconds: startSeconds, endSeconds: endSeconds)
    }
}

/// Validation errors returned when parsing command-line arguments for `phaslit-analyze`.
enum CLIParseError: Error, Equatable, LocalizedError, Sendable {
    case missingInputPath
    case unexpectedPositionalArgument(String)
    case unknownOption(String)
    case missingOptionValue(String)
    case invalidFFTSize(String)
    case invalidHopSize(String)
    case incompatibleDSPConfiguration(fftSize: Int, hopSize: Int)
    case invalidSection(String)
    case invalidAxis(String)

    var errorDescription: String? {
        switch self {
        case .missingInputPath:
            return "Specify a local audio file path to analyze. See --help for usage."
        case .unexpectedPositionalArgument(let argument):
            return "Unexpected positional argument: \(argument)"
        case .unknownOption(let option):
            return "Unknown option: \(option)"
        case .missingOptionValue(let option):
            return "Missing value for option \(option)."
        case .invalidFFTSize(let value):
            return "Invalid --fft-size (\(value)). Specify a power of two >= 4 (e.g. 1024, 2048, 4096)."
        case .invalidHopSize(let value):
            return "Invalid --hop-size (\(value)). Specify a positive integer."
        case .incompatibleDSPConfiguration(let fftSize, let hopSize):
            return "Invalid STFT configuration (fftSize: \(fftSize), hopSize: \(hopSize)). "
                + "hopSize must be a divisor of fftSize/2 or less."
        case .invalidSection(let value):
            return "Invalid --section (\(value)). Use <start>-<end> seconds format (e.g. 10-40, 12.5-30.0, 15-, -20)."
        case .invalidAxis(let value):
            return "Invalid --axis (\(value)). Specify either 'space' or 'motion'."
        }
    }
}

/// Parsed command-line options for the offline DSP benchmark CLI (`phaslit-analyze`).
struct CLIOptions: Equatable, Sendable {
    let inputPath: String
    let fftSize: Int
    let hopSize: Int
    let section: SectionRange?
    let axis: SpatialSlitAxis
    let showHelp: Bool

    var dspConfiguration: DSPConfiguration {
        DSPConfiguration(fftSize: fftSize, hopSize: hopSize)
    }

    static let usageText: String = """
        Usage:
          swift run phaslit-analyze <audio-file-path> [options]

        Options:
          --fft-size <N>           STFT FFT size (power of two >= 4; default: 2048)
          --hop-size <N>           STFT hop size (divisor of fftSize, <= fftSize/2; default: fftSize/4)
          --section <START>-<END>  Analyze only a time range in seconds (e.g. 10-40, 12.5-30.0, 15-, -20)
          --axis <space|motion>    Separation axis: space (stereo pan) or motion (temporal contrast; default: space)
          -h, --help               Show this help message

        Notes:
          - Supports local audio formats readable by AVAudioFile (MP3, WAV, AIFF, FLAC, M4A, etc.).
          - Outputs quantitative DSP isolation and 2D spectrum metrics to stdout only (no audio export).
        """

    /// Parses command-line arguments excluding the executable name (`Array(CommandLine.arguments.dropFirst())`).
    static func parse(_ arguments: [String]) throws -> CLIOptions {
        var inputPath: String?
        var fftSize = DSPConfiguration.defaultFFTSize
        var explicitHopSize: Int?
        var section: SectionRange?
        var axis: SpatialSlitAxis = .space
        var showHelp = false
        var treatRemainingAsPositional = false

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]

            if treatRemainingAsPositional {
                try assignPositional(arg, into: &inputPath)
                index += 1
                continue
            }

            if arg == "--" {
                treatRemainingAsPositional = true
                index += 1
                continue
            }

            if arg == "-h" || arg == "--help" {
                showHelp = true
                index += 1
                continue
            }

            if let value = extractOptionValue(flag: "--fft-size", from: arguments, index: &index) {
                fftSize = try parseFFTSize(value)
                continue
            }
            if arg == "--fft-size" {
                throw CLIParseError.missingOptionValue("--fft-size")
            }

            if let value = extractOptionValue(flag: "--hop-size", from: arguments, index: &index) {
                explicitHopSize = try parseHopSize(value)
                continue
            }
            if arg == "--hop-size" {
                throw CLIParseError.missingOptionValue("--hop-size")
            }

            if let value = extractOptionValue(flag: "--section", from: arguments, index: &index) {
                section = try SectionRange.parse(value)
                continue
            }
            if arg == "--section" {
                throw CLIParseError.missingOptionValue("--section")
            }

            if let value = extractOptionValue(flag: "--axis", from: arguments, index: &index) {
                axis = try parseAxis(value)
                continue
            }
            if arg == "--axis" {
                throw CLIParseError.missingOptionValue("--axis")
            }

            if arg.hasPrefix("-") && arg != "-" {
                throw CLIParseError.unknownOption(arg)
            }

            try assignPositional(arg, into: &inputPath)
            index += 1
        }

        let resolvedHopSize = explicitHopSize ?? max(1, fftSize / 4)
        let config = DSPConfiguration(fftSize: fftSize, hopSize: resolvedHopSize)
        guard config.supportsPerfectReconstruction else {
            throw CLIParseError.incompatibleDSPConfiguration(fftSize: fftSize, hopSize: resolvedHopSize)
        }

        if showHelp {
            return CLIOptions(
                inputPath: inputPath ?? "",
                fftSize: fftSize,
                hopSize: resolvedHopSize,
                section: section,
                axis: axis,
                showHelp: true
            )
        }

        guard let resolvedPath = inputPath, !resolvedPath.isEmpty else {
            throw CLIParseError.missingInputPath
        }

        return CLIOptions(
            inputPath: resolvedPath,
            fftSize: fftSize,
            hopSize: resolvedHopSize,
            section: section,
            axis: axis,
            showHelp: false
        )
    }

    private static func assignPositional(_ arg: String, into inputPath: inout String?) throws {
        if inputPath != nil {
            throw CLIParseError.unexpectedPositionalArgument(arg)
        }
        inputPath = arg
    }

    private static func extractOptionValue(flag: String, from arguments: [String], index: inout Int) -> String? {
        let arg = arguments[index]
        let prefix = "\(flag)="
        if arg.hasPrefix(prefix) {
            index += 1
            return String(arg.dropFirst(prefix.count))
        }
        if arg == flag {
            guard index + 1 < arguments.count else {
                return nil
            }
            let value = arguments[index + 1]
            index += 2
            return value
        }
        return nil
    }

    private static func parseFFTSize(_ rawValue: String) throws -> Int {
        guard let parsed = Int(rawValue), parsed >= 4, (parsed & (parsed - 1)) == 0 else {
            throw CLIParseError.invalidFFTSize(rawValue)
        }
        return parsed
    }

    private static func parseHopSize(_ rawValue: String) throws -> Int {
        guard let parsed = Int(rawValue), parsed > 0 else {
            throw CLIParseError.invalidHopSize(rawValue)
        }
        return parsed
    }

    private static func parseAxis(_ rawValue: String) throws -> SpatialSlitAxis {
        guard let parsed = SpatialSlitAxis(rawValue: rawValue) else {
            throw CLIParseError.invalidAxis(rawValue)
        }
        return parsed
    }
}
