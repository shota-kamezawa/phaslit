import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitBenchmark

@Suite("CLIOptions Tests")
struct CLIOptionsTests {
    @Test("Parses minimal input path with default STFT settings")
    func parsesMinimalArguments() throws {
        // When
        let options = try CLIOptions.parse(["/path/to/audio.wav"])

        // Then
        #expect(options.inputPath == "/path/to/audio.wav")
        #expect(options.fftSize == DSPConfiguration.defaultFFTSize)
        #expect(options.hopSize == DSPConfiguration.defaultHopSize)
        #expect(options.section == nil)
        #expect(options.axis == .space)
        #expect(!options.showHelp)
        #expect(options.dspConfiguration.supportsPerfectReconstruction)
    }

    @Test(
        "Derives 75% overlap hop size automatically when --fft-size changes",
        arguments: [
            (["sample.mp3", "--fft-size", "1024"], 1024, 256),
            (["--fft-size=4096", "sample.flac"], 4096, 1024),
        ]
    )
    func derivesDefaultHopSizeFromFFTSize(args: [String], expectedFFTSize: Int, expectedHopSize: Int) throws {
        // When
        let options = try CLIOptions.parse(args)

        // Then
        #expect(options.fftSize == expectedFFTSize)
        #expect(options.hopSize == expectedHopSize)
    }

    struct SupportedOptionsCase: Sendable, CustomTestStringConvertible {
        let label: String
        let args: [String]
        let expectedInputPath: String
        let expectedFFTSize: Int
        let expectedHopSize: Int
        let expectedSection: SectionRange?
        let expectedAxis: SpatialSlitAxis

        var testDescription: String { label }
    }

    @Test(
        "Parses explicit --hop-size, --section variants, --axis, and -- positional delimiter",
        arguments: [
            SupportedOptionsCase(
                label: "bounded section, explicit hop, motion axis, and -- delimiter",
                args: [
                    "--fft-size", "2048",
                    "--hop-size", "1024",
                    "--section", "12.5-45.25",
                    "--axis", "motion",
                    "--",
                    "-leading-dash.wav",
                ],
                expectedInputPath: "-leading-dash.wav",
                expectedFFTSize: 2048,
                expectedHopSize: 1024,
                expectedSection: SectionRange(startSeconds: 12.5, endSeconds: 45.25),
                expectedAxis: .motion
            ),
            SupportedOptionsCase(
                label: "open-ended section and space axis",
                args: ["--section=15-", "--axis=space", "clip.wav"],
                expectedInputPath: "clip.wav",
                expectedFFTSize: DSPConfiguration.defaultFFTSize,
                expectedHopSize: DSPConfiguration.defaultHopSize,
                expectedSection: SectionRange(startSeconds: 15.0, endSeconds: nil),
                expectedAxis: .space
            ),
            SupportedOptionsCase(
                label: "open-start section and motion axis",
                args: ["--section=-20.5", "--axis=motion", "clip.wav"],
                expectedInputPath: "clip.wav",
                expectedFFTSize: DSPConfiguration.defaultFFTSize,
                expectedHopSize: DSPConfiguration.defaultHopSize,
                expectedSection: SectionRange(startSeconds: 0.0, endSeconds: 20.5),
                expectedAxis: .motion
            ),
        ]
    )
    func parsesAllSupportedOptions(testCase: SupportedOptionsCase) throws {
        // When
        let options = try CLIOptions.parse(testCase.args)

        // Then
        #expect(options.inputPath == testCase.expectedInputPath)
        #expect(options.fftSize == testCase.expectedFFTSize)
        #expect(options.hopSize == testCase.expectedHopSize)
        #expect(options.section == testCase.expectedSection)
        #expect(options.axis == testCase.expectedAxis)
    }

    @Test(
        "Supports --help and -h without requiring an input file path",
        arguments: ["-h", "--help"]
    )
    func parsesHelpFlag(flag: String) throws {
        // When
        let options = try CLIOptions.parse([flag])

        // Then
        #expect(options.showHelp)
    }

    @Test("Usage text documents --axis option and its default")
    func usageTextDocumentsAxisOption() {
        #expect(CLIOptions.usageText.contains("--axis <space|motion>"))
        #expect(CLIOptions.usageText.contains("default: space"))
    }

    struct InvalidArgumentsCase: Sendable, CustomTestStringConvertible {
        let label: String
        let args: [String]
        let expectedError: CLIParseError

        var testDescription: String { label }
    }

    @Test(
        "Rejects invalid arguments, incompatible STFT sizes, malformed sections, and invalid axes",
        arguments: [
            InvalidArgumentsCase(label: "empty args", args: [], expectedError: .missingInputPath),
            InvalidArgumentsCase(
                label: "extra positional arg", args: ["a.wav", "b.wav"],
                expectedError: .unexpectedPositionalArgument("b.wav")),
            InvalidArgumentsCase(
                label: "unknown option", args: ["--unknown", "a.wav"], expectedError: .unknownOption("--unknown")),
            InvalidArgumentsCase(
                label: "missing --fft-size value", args: ["a.wav", "--fft-size"],
                expectedError: .missingOptionValue("--fft-size")),
            InvalidArgumentsCase(
                label: "missing --hop-size value", args: ["a.wav", "--hop-size"],
                expectedError: .missingOptionValue("--hop-size")),
            InvalidArgumentsCase(
                label: "missing --section value", args: ["a.wav", "--section"],
                expectedError: .missingOptionValue("--section")),
            InvalidArgumentsCase(
                label: "missing --axis value", args: ["a.wav", "--axis"], expectedError: .missingOptionValue("--axis")),
            InvalidArgumentsCase(
                label: "non-power-of-two FFT", args: ["a.wav", "--fft-size", "1500"],
                expectedError: .invalidFFTSize("1500")),
            InvalidArgumentsCase(
                label: "too small FFT", args: ["a.wav", "--fft-size", "2"], expectedError: .invalidFFTSize("2")),
            InvalidArgumentsCase(
                label: "zero hop size", args: ["a.wav", "--hop-size", "0"], expectedError: .invalidHopSize("0")),
            InvalidArgumentsCase(
                label: "incompatible FFT/hop (1024/768)",
                args: ["a.wav", "--fft-size", "1024", "--hop-size", "768"],
                expectedError: .incompatibleDSPConfiguration(fftSize: 1024, hopSize: 768)
            ),
            InvalidArgumentsCase(
                label: "non-divisor FFT/hop (1024/300)",
                args: ["a.wav", "--fft-size", "1024", "--hop-size", "300"],
                expectedError: .incompatibleDSPConfiguration(fftSize: 1024, hopSize: 300)
            ),
            InvalidArgumentsCase(
                label: "inverted section range", args: ["a.wav", "--section", "20-10"],
                expectedError: .invalidSection("20-10")),
            InvalidArgumentsCase(
                label: "negative section start", args: ["a.wav", "--section", "-5-10"],
                expectedError: .invalidSection("-5-10")),
            InvalidArgumentsCase(
                label: "bare hyphen section", args: ["a.wav", "--section", "-"], expectedError: .invalidSection("-")),
            InvalidArgumentsCase(
                label: "section without delimiter", args: ["a.wav", "--section", "10"],
                expectedError: .invalidSection("10")),
            InvalidArgumentsCase(
                label: "unknown axis", args: ["a.wav", "--axis", "foo"], expectedError: .invalidAxis("foo")),
            InvalidArgumentsCase(
                label: "uppercase axis rejected", args: ["a.wav", "--axis=MOTION"],
                expectedError: .invalidAxis("MOTION")),
            InvalidArgumentsCase(label: "empty axis", args: ["a.wav", "--axis="], expectedError: .invalidAxis("")),
        ]
    )
    func rejectsInvalidArguments(testCase: InvalidArgumentsCase) {
        #expect(throws: testCase.expectedError) {
            _ = try CLIOptions.parse(testCase.args)
        }
    }

    struct ErrorDescriptionCase: Sendable, CustomTestStringConvertible {
        let label: String
        let error: CLIParseError
        let expectedSubstring: String

        var testDescription: String { label }
    }

    private static let errorDescriptionCases: [ErrorDescriptionCase] = [
        ErrorDescriptionCase(label: "missingInputPath", error: .missingInputPath, expectedSubstring: "--help"),
        ErrorDescriptionCase(
            label: "unexpectedPositionalArgument",
            error: .unexpectedPositionalArgument("extra.wav"),
            expectedSubstring: "extra.wav"
        ),
        ErrorDescriptionCase(
            label: "unknownOption", error: .unknownOption("--bogus"), expectedSubstring: "--bogus"),
        ErrorDescriptionCase(
            label: "missingOptionValue", error: .missingOptionValue("--fft-size"), expectedSubstring: "--fft-size"),
        ErrorDescriptionCase(label: "invalidFFTSize", error: .invalidFFTSize("1500"), expectedSubstring: "1500"),
        ErrorDescriptionCase(label: "invalidHopSize", error: .invalidHopSize("0"), expectedSubstring: "0"),
        ErrorDescriptionCase(
            label: "incompatibleDSPConfiguration",
            error: .incompatibleDSPConfiguration(fftSize: 1024, hopSize: 768),
            expectedSubstring: "fftSize: 1024, hopSize: 768"
        ),
        ErrorDescriptionCase(
            label: "invalidSection", error: .invalidSection("20-10"), expectedSubstring: "20-10"),
        ErrorDescriptionCase(label: "invalidAxis", error: .invalidAxis("foo"), expectedSubstring: "foo"),
    ]

    @Test(
        "Formats English error descriptions with embedded argument values",
        arguments: errorDescriptionCases
    )
    func formatsEnglishErrorDescriptions(testCase: ErrorDescriptionCase) {
        // When
        let description = testCase.error.errorDescription ?? ""

        // Then
        #expect(description.contains(testCase.expectedSubstring))
    }

    @Test("Produces distinct error descriptions across all CLIParseError cases")
    func errorDescriptionsAreDistinct() {
        let errors = Self.errorDescriptionCases.map(\.error)
        let descriptions = Set(errors.compactMap(\.errorDescription))
        #expect(descriptions.count == errors.count)
    }
}
