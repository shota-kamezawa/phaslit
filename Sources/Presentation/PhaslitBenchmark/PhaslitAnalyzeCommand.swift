import Foundation

/// Entry point for the `phaslit-analyze` offline DSP quantitative benchmark CLI.
@main
struct PhaslitAnalyzeCommand {
    static func main() {
        let exitCode = run(arguments: Array(CommandLine.arguments.dropFirst()))
        if exitCode != 0 {
            exit(exitCode)
        }
    }

    /// Executes the CLI pipeline and returns a POSIX exit status (`0` on success).
    static func run(
        arguments: [String],
        stdout: (String) -> Void = { print($0) },
        stderr: (String) -> Void = { message in
            if let data = "\(message)\n".data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
    ) -> Int32 {
        do {
            let options = try CLIOptions.parse(arguments)
            if options.showHelp {
                stdout(CLIOptions.usageText)
                return 0
            }

            let audio = try AudioFileLoader.load(path: options.inputPath, section: options.section)
            let report = try OfflineDSPAnalyzer.analyze(
                audio: audio,
                configuration: options.dspConfiguration,
                axis: options.axis
            )
            stdout(ReportFormatter.format(report))
            return 0
        } catch {
            stderr("Error: \(error.localizedDescription)")
            return 1
        }
    }
}
