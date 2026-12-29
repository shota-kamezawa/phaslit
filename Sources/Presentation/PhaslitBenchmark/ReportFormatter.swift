import Foundation
import PhaslitDSP

/// Formats an `AnalysisReport` into a human-readable plain-text report for stdout.
enum ReportFormatter {
    private static let barMaxWidth = 30

    static func format(_ report: AnalysisReport) -> String {
        var lines: [String] = []

        lines.append("=== Phaslit Offline DSP Analysis ===")
        lines.append("File:        \(report.fileName) (\(report.formatLabel))")
        lines.append("Path:        \(report.filePath)")
        let channelNote =
            report.sourceChannelCount == 1
            ? "1 ch (mono duplicated to stereo)"
            : "\(report.sourceChannelCount) ch"
        let srText = String(format: "%.0f Hz", report.sampleRate)
        let totalDurText = String(format: "%.2f s", report.totalDurationSeconds)
        lines.append("Audio:       \(srText) | \(channelNote) | Total \(totalDurText)")

        let sectionDur = max(0.0, report.sectionEndSeconds - report.sectionStartSeconds)
        let sectionText = String(
            format: "%.2f s - %.2f s (%.2f s, %d frames)",
            report.sectionStartSeconds,
            report.sectionEndSeconds,
            sectionDur,
            report.analyzedFrameCount
        )
        lines.append("Section:     \(sectionText)")

        let overlapPercent = report.dspConfiguration.overlapRatio * 100.0
        let latencyMs = Double(report.dspConfiguration.fftSize) / report.sampleRate * 1_000.0
        let stftText = String(
            format: "FFT=%d | Hop=%d (%.0f%% overlap) | Latency=%.2f ms",
            report.dspConfiguration.fftSize,
            report.dspConfiguration.hopSize,
            overlapPercent,
            latencyMs
        )
        lines.append("STFT:        \(stftText)")
        lines.append("Axis:        \(formatAxisLabel(report.axis))")
        lines.append("")

        lines.append("--- Input Metrics ---")
        let input = report.inputMetrics
        let rmsLine =
            "RMS (dBFS):  L=\(formatDB(input.leftRMSDB)) | R=\(formatDB(input.rightRMSDB))"
            + " | Total=\(formatDB(input.totalRMSDB))"
        lines.append(rmsLine)
        let msLine =
            "Mid / Side:  M=\(formatDB(input.midRMSDB)) | S=\(formatDB(input.sideRMSDB))"
            + " | M-S Ratio=\(formatOptionalSignedDB(input.midSideRatioDB))"
            + " | L/R Corr=\(String(format: "%+.4f", input.lrCorrelation))"
        lines.append(msLine)
        lines.append("")

        lines.append("--- Scenario Isolation & Gain Stability ---")
        let header =
            padRight("Scenario", to: 16)
            + " " + padRight("Params", to: 30)
            + " " + padLeft("dL(dB)", to: 8)
            + " " + padLeft("dR(dB)", to: 8)
            + " " + padLeft("M-S(dB)", to: 8)
            + " " + padLeft("gL", to: 6)
            + " " + padLeft("gR", to: 6)
            + " " + padLeft("dgL (rel)", to: 14)
            + " " + padLeft("dgR (rel)", to: 14)
        lines.append(header)
        lines.append(String(repeating: "-", count: header.count))

        for item in report.scenarioResults {
            let deltaLText = formatGainDelta(
                absDelta: item.meanAbsGainDeltaL,
                relDelta: item.relativeGainDeltaL
            )
            let deltaRText = formatGainDelta(
                absDelta: item.meanAbsGainDeltaR,
                relDelta: item.relativeGainDeltaR
            )
            let row =
                padRight(item.scenario.name, to: 16)
                + " " + padRight(formatParameterSummary(item.scenario.parameters), to: 30)
                + " " + padLeft(formatOptionalSignedDBValue(item.deltaLeftDB), to: 8)
                + " " + padLeft(formatOptionalSignedDBValue(item.deltaRightDB), to: 8)
                + " " + padLeft(formatOptionalSignedDBValue(item.outputMidSideRatioDB), to: 8)
                + " " + padLeft(String(format: "%.3f", item.meanGainL), to: 6)
                + " " + padLeft(String(format: "%.3f", item.meanGainR), to: 6)
                + " " + padLeft(deltaLText, to: 14)
                + " " + padLeft(deltaRText, to: 14)
            lines.append(row)
        }
        lines.append(
            "Note: gL/gR & dgL/dgR are measured on active STFT bins (200-4500 Hz; Bass Focus uses 40-250 Hz)."
        )
        lines.append("")

        lines.append("--- 2D Spectrum Map Mean Normalized Distribution ---")
        let dist = report.spectrumDistribution
        let grid = dist.gridConfiguration
        let midLow = Int(dist.midBandRangeHz.lowerBound.rounded())
        let midHigh = Int(dist.midBandRangeHz.upperBound.rounded())
        let axisColumnUnit = report.axis == .motion ? "motion cols" : "pan cols"
        lines.append(
            "Grid: \(grid.panColumns) \(axisColumnUnit) x \(grid.frequencyBands) log-freq bands"
                + " | Axis: \(report.axis.rawValue) | Hops: \(dist.analyzedHopCount) | Mid Band: \(midLow)-\(midHigh) Hz"
        )

        if dist.panPositions.count >= 5 {
            let lastCol = dist.panPositions.count - 1
            let midLeftCol = lastCol / 4
            let centerCol = lastCol / 2
            let midRightCol = (lastCol * 3) / 4

            let keyFull: String
            let keyMid: String
            switch report.axis {
            case .space:
                keyFull = String(
                    format:
                        "Key Pan (Full):  L(-1.0)=%.3f | ML(-0.5)=%.3f | C(0.0)=%.3f | MR(+0.5)=%.3f | R(+1.0)=%.3f",
                    dist.fullBandColumnMeans[0],
                    dist.fullBandColumnMeans[midLeftCol],
                    dist.fullBandColumnMeans[centerCol],
                    dist.fullBandColumnMeans[midRightCol],
                    dist.fullBandColumnMeans[lastCol]
                )
                keyMid = String(
                    format:
                        "Key Pan (Mid):   L(-1.0)=%.3f | ML(-0.5)=%.3f | C(0.0)=%.3f | MR(+0.5)=%.3f | R(+1.0)=%.3f",
                    dist.midBandColumnMeans[0],
                    dist.midBandColumnMeans[midLeftCol],
                    dist.midBandColumnMeans[centerCol],
                    dist.midBandColumnMeans[midRightCol],
                    dist.midBandColumnMeans[lastCol]
                )
            case .motion:
                keyFull = String(
                    format:
                        "Key Motion (Full): Steady(-1.0)=%.3f | Low(-0.5)=%.3f | Neutral(0.0)=%.3f | High(+0.5)=%.3f | Lead(+1.0)=%.3f",
                    dist.fullBandColumnMeans[0],
                    dist.fullBandColumnMeans[midLeftCol],
                    dist.fullBandColumnMeans[centerCol],
                    dist.fullBandColumnMeans[midRightCol],
                    dist.fullBandColumnMeans[lastCol]
                )
                keyMid = String(
                    format:
                        "Key Motion (Mid):  Steady(-1.0)=%.3f | Low(-0.5)=%.3f | Neutral(0.0)=%.3f | High(+0.5)=%.3f | Lead(+1.0)=%.3f",
                    dist.midBandColumnMeans[0],
                    dist.midBandColumnMeans[midLeftCol],
                    dist.midBandColumnMeans[centerCol],
                    dist.midBandColumnMeans[midRightCol],
                    dist.midBandColumnMeans[lastCol]
                )
            }
            lines.append(keyFull)
            lines.append(keyMid)
        }

        let axisColHeader = report.axis == .motion ? "Motion" : "Pan"
        let mapHeader =
            padLeft("Col", to: 3)
            + " " + padLeft(axisColHeader, to: 6)
            + " " + padLeft("Full", to: 6)
            + " " + padLeft("Mid", to: 6)
            + "  Mid Distribution"
        lines.append(mapHeader)
        lines.append(String(repeating: "-", count: mapHeader.count + 16))

        for col in 0..<dist.panPositions.count {
            let pan = dist.panPositions[col]
            let fullMean = dist.fullBandColumnMeans[col]
            let midMean = dist.midBandColumnMeans[col]
            let barCount = min(barMaxWidth, max(0, Int((midMean * Double(barMaxWidth)).rounded())))
            let bar = String(repeating: "#", count: barCount)
            let row =
                padLeft("\(col)", to: 3)
                + " " + padLeft(String(format: "%+.2f", pan), to: 6)
                + " " + padLeft(String(format: "%.3f", fullMean), to: 6)
                + " " + padLeft(String(format: "%.3f", midMean), to: 6)
                + "  |\(bar)"
            lines.append(row)
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Formatting Helpers

    private static func formatAxisLabel(_ axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return "space (stereo pan)"
        case .motion:
            return "motion (temporal contrast)"
        }
    }

    private static func formatParameterSummary(_ params: SpatialParameters) -> String {
        let modeTag = params.mode == .isolate ? "iso" : "cut"
        let positionPrefix = params.axis == .motion ? "m" : "p"
        var parts = [
            String(format: "\(positionPrefix)=%+.2f", params.pan),
            String(format: "w=%.2f", params.width),
            modeTag,
        ]
        if params.monoMonitor {
            parts.append("mono")
        }
        if params.hpfEnabled {
            parts.append("HPF\(Int(params.hpfFrequencyHz.rounded()))")
        }
        if params.lpfEnabled {
            parts.append("LPF\(Int(params.lpfFrequencyHz.rounded()))")
        }
        return parts.joined(separator: " ")
    }

    private static func formatDB(_ value: Double) -> String {
        if value.isInfinite {
            return value.sign == .minus ? "-inf dB" : "+inf dB"
        }
        guard value.isFinite else {
            return "N/A"
        }
        return String(format: "%.2f dB", value)
    }

    private static func formatOptionalSignedDB(_ value: Double?) -> String {
        guard let value else {
            return "N/A"
        }
        if value.isInfinite {
            return value.sign == .minus ? "-inf dB" : "+inf dB"
        }
        guard value.isFinite else {
            return "N/A"
        }
        return String(format: "%+.2f dB", value)
    }

    private static func formatOptionalSignedDBValue(_ value: Double?) -> String {
        guard let value else {
            return "N/A"
        }
        if value.isInfinite {
            return value.sign == .minus ? "-inf" : "+inf"
        }
        guard value.isFinite else {
            return "N/A"
        }
        return String(format: "%+.2f", value)
    }

    private static func formatGainDelta(absDelta: Double, relDelta: Double) -> String {
        let percent = relDelta * 100.0
        return String(format: "%.3f (%5.1f%%)", absDelta, percent)
    }

    private static func padLeft(_ text: String, to width: Int) -> String {
        guard text.count < width else {
            return text
        }
        return String(repeating: " ", count: width - text.count) + text
    }

    private static func padRight(_ text: String, to width: Int) -> String {
        guard text.count < width else {
            return text
        }
        return text + String(repeating: " ", count: width - text.count)
    }
}
