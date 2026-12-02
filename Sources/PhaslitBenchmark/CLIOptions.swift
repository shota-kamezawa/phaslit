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

    var errorDescription: String? {
        switch self {
        case .missingInputPath:
            return "解析対象のローカル音声ファイルパスを指定してください。使い方は --help を参照してください。"
        case .unexpectedPositionalArgument(let argument):
            return "想定外の位置引数が指定されました: \(argument)"
        case .unknownOption(let option):
            return "不明なオプションです: \(option)"
        case .missingOptionValue(let option):
            return "オプション \(option) に値が指定されていません。"
        case .invalidFFTSize(let value):
            return "--fft-size が無効です (\(value))。4 以上の 2 の累乗（例: 1024, 2048, 4096）を指定してください。"
        case .invalidHopSize(let value):
            return "--hop-size が無効です (\(value))。正の整数を指定してください。"
        case .incompatibleDSPConfiguration(let fftSize, let hopSize):
            return "STFT 設定が無効です (fftSize: \(fftSize), hopSize: \(hopSize))。"
                + "hopSize は fftSize/2 以下の約数である必要があります。"
        case .invalidSection(let value):
            return "--section が無効です (\(value))。<開始秒>-<終了秒>（例: 10-40, 12.5-30.0, 15-, -20）形式で指定してください。"
        }
    }
}

/// Parsed command-line options for the offline DSP benchmark CLI (`phaslit-analyze`).
struct CLIOptions: Equatable, Sendable {
    let inputPath: String
    let fftSize: Int
    let hopSize: Int
    let section: SectionRange?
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
}
