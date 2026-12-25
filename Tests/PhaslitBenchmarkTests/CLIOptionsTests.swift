import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitBenchmark

@Suite("CLIOptions Tests")
struct CLIOptionsTests {
    @Test("Parses minimal input path with default STFT settings")
    func parsesMinimalArguments() throws {
        let options = try CLIOptions.parse(["/path/to/audio.wav"])

        #expect(options.inputPath == "/path/to/audio.wav")
        #expect(options.fftSize == DSPConfiguration.defaultFFTSize)
        #expect(options.hopSize == DSPConfiguration.defaultHopSize)
        #expect(options.section == nil)
        #expect(!options.showHelp)
        #expect(options.dspConfiguration.supportsPerfectReconstruction)
    }

    @Test("Derives 75% overlap hop size automatically when --fft-size changes")
    func derivesDefaultHopSizeFromFFTSize() throws {
        let options1024 = try CLIOptions.parse(["sample.mp3", "--fft-size", "1024"])
        #expect(options1024.fftSize == 1024)
        #expect(options1024.hopSize == 256)

        let options4096 = try CLIOptions.parse(["--fft-size=4096", "sample.flac"])
        #expect(options4096.fftSize == 4096)
        #expect(options4096.hopSize == 1024)
    }

    @Test("Parses explicit --hop-size, --section variants, and -- positional delimiter")
    func parsesAllSupportedOptions() throws {
        let bounded = try CLIOptions.parse([
            "--fft-size", "2048",
            "--hop-size", "1024",
            "--section", "12.5-45.25",
            "--",
            "-leading-dash.wav",
        ])
        #expect(bounded.inputPath == "-leading-dash.wav")
        #expect(bounded.fftSize == 2048)
        #expect(bounded.hopSize == 1024)
        #expect(bounded.section == SectionRange(startSeconds: 12.5, endSeconds: 45.25))

        let openEnd = try CLIOptions.parse(["--section=15-", "clip.wav"])
        #expect(openEnd.section == SectionRange(startSeconds: 15.0, endSeconds: nil))

        let openStart = try CLIOptions.parse(["--section=-20.5", "clip.wav"])
        #expect(openStart.section == SectionRange(startSeconds: 0.0, endSeconds: 20.5))
    }

    @Test("Supports --help and -h without requiring an input file path")
    func parsesHelpFlag() throws {
        let shortHelp = try CLIOptions.parse(["-h"])
        #expect(shortHelp.showHelp)

        let longHelp = try CLIOptions.parse(["--help"])
        #expect(longHelp.showHelp)
    }

    @Test("Rejects invalid arguments, incompatible STFT sizes, and malformed sections")
    func rejectsInvalidArguments() {
        #expect(throws: CLIParseError.missingInputPath) {
            _ = try CLIOptions.parse([])
        }
        #expect(throws: CLIParseError.unexpectedPositionalArgument("b.wav")) {
            _ = try CLIOptions.parse(["a.wav", "b.wav"])
        }
        #expect(throws: CLIParseError.unknownOption("--unknown")) {
            _ = try CLIOptions.parse(["--unknown", "a.wav"])
        }
        #expect(throws: CLIParseError.missingOptionValue("--fft-size")) {
            _ = try CLIOptions.parse(["a.wav", "--fft-size"])
        }
        #expect(throws: CLIParseError.missingOptionValue("--hop-size")) {
            _ = try CLIOptions.parse(["a.wav", "--hop-size"])
        }
        #expect(throws: CLIParseError.missingOptionValue("--section")) {
            _ = try CLIOptions.parse(["a.wav", "--section"])
        }
        #expect(throws: CLIParseError.invalidFFTSize("1500")) {
            _ = try CLIOptions.parse(["a.wav", "--fft-size", "1500"])
        }
        #expect(throws: CLIParseError.invalidFFTSize("2")) {
            _ = try CLIOptions.parse(["a.wav", "--fft-size", "2"])
        }
        #expect(throws: CLIParseError.invalidHopSize("0")) {
            _ = try CLIOptions.parse(["a.wav", "--hop-size", "0"])
        }
        #expect(throws: CLIParseError.incompatibleDSPConfiguration(fftSize: 1024, hopSize: 768)) {
            _ = try CLIOptions.parse(["a.wav", "--fft-size", "1024", "--hop-size", "768"])
        }
        #expect(throws: CLIParseError.incompatibleDSPConfiguration(fftSize: 1024, hopSize: 300)) {
            _ = try CLIOptions.parse(["a.wav", "--fft-size", "1024", "--hop-size", "300"])
        }
        #expect(throws: CLIParseError.invalidSection("20-10")) {
            _ = try CLIOptions.parse(["a.wav", "--section", "20-10"])
        }
        #expect(throws: CLIParseError.invalidSection("-5-10")) {
            _ = try CLIOptions.parse(["a.wav", "--section", "-5-10"])
        }
        #expect(throws: CLIParseError.invalidSection("-")) {
            _ = try CLIOptions.parse(["a.wav", "--section", "-"])
        }
        #expect(throws: CLIParseError.invalidSection("10")) {
            _ = try CLIOptions.parse(["a.wav", "--section", "10"])
        }
    }

    @Test("Formats English error descriptions with embedded argument values")
    func formatsEnglishErrorDescriptions() {
        let cases: [(CLIParseError, String)] = [
            (.missingInputPath, "--help"),
            (.unexpectedPositionalArgument("extra.wav"), "extra.wav"),
            (.unknownOption("--bogus"), "--bogus"),
            (.missingOptionValue("--fft-size"), "--fft-size"),
            (.invalidFFTSize("1500"), "1500"),
            (.invalidHopSize("0"), "0"),
            (.incompatibleDSPConfiguration(fftSize: 1024, hopSize: 768), "fftSize: 1024, hopSize: 768"),
            (.invalidSection("20-10"), "20-10"),
        ]

        let descriptions = cases.map { $0.0.errorDescription }
        #expect(Set(descriptions.compactMap { $0 }).count == cases.count)
        for (error, expectedSubstring) in cases {
            let description = error.errorDescription ?? ""
            #expect(description.contains(expectedSubstring))
        }
    }
}
