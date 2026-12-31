import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture
import PhaslitLocalization

/// Stateless formatting and logarithmic frequency slider conversion helpers shared across UI and ViewModels.
package enum PhaslitFormatting {
    package static let centerSnapTolerance: Float = 0.005
    package static let makeupGainDefaultTolerance: Float = 0.005

    package static func formatPlaybackTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else {
            return "0:00"
        }
        let totalSeconds = Int(time.rounded(.down))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    package static func formatPrecisePlaybackTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else {
            return "0:00.0"
        }
        let totalTenths = Int((time * 10.0).rounded())
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, minutes, seconds, tenths)
        }
        return String(format: "%d:%02d.%d", minutes, seconds, tenths)
    }

    package static func formatPlaybackRate(_ rate: Float) -> String {
        String(format: "%.2fx", AudioFilePlaybackSpeed.clamped(rate))
    }

    package static func formatPitchTransposeValue(semitones: Int) -> String {
        let clamped = PitchTranspose.clamped(semitones)
        if clamped > 0 {
            return "+\(clamped)"
        }
        return "\(clamped)"
    }

    package static func formatPitchTranspose(semitones: Int) -> String {
        PhaslitL10n.format("transpose.value.compact", formatPitchTransposeValue(semitones: semitones))
    }

    package static func formatPitchTranspose(_ transpose: PitchTranspose) -> String {
        formatPitchTranspose(semitones: transpose.semitones)
    }

    package static func formatPitchTransposeLong(semitones: Int) -> String {
        let clamped = PitchTranspose.clamped(semitones)
        let key = abs(clamped) == 1 ? "transpose.value.singular" : "transpose.value.plural"
        return PhaslitL10n.format(key, formatPitchTransposeValue(semitones: clamped))
    }

    package static func formatPitchTransposeLong(_ transpose: PitchTranspose) -> String {
        formatPitchTransposeLong(semitones: transpose.semitones)
    }

    package static func formatChannelSummary(channelCount: Int) -> String {
        switch channelCount {
        case 1:
            return PhaslitL10n.string("format.channel.monoToStereo")
        case 2:
            return PhaslitL10n.string("format.channel.stereo")
        default:
            return PhaslitL10n.format("format.channel.multiToStereo", channelCount)
        }
    }

    package static func formatFileSummary(_ file: AudioFileMetadata) -> String {
        [
            file.formatLabel,
            formatSampleRate(file.sampleRate),
            formatChannelSummary(channelCount: file.channelCount),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: PhaslitL10n.string("format.separator.dot"))
    }

    package static func formatPan(_ pan: Float) -> String {
        if abs(pan) < centerSnapTolerance {
            return "C (0.00)"
        }
        if pan < 0 {
            return String(format: "L %.2f", abs(pan))
        }
        return String(format: "R %.2f", pan)
    }

    package static func formatAxisLabel(_ axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spatial.axis.space")
        case .motion:
            return PhaslitL10n.string("spatial.axis.motion")
        }
    }

    package static func formatPosition(_ position: Float, axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return formatPan(position)
        case .motion:
            guard position.isFinite, abs(position) >= centerSnapTolerance else {
                return "0 (0.00)"
            }
            if position < 0 {
                return String(
                    format: "%@ -%.2f",
                    PhaslitL10n.string("spatial.motion.backing"),
                    abs(position)
                )
            }
            return String(
                format: "%@ +%.2f",
                PhaslitL10n.string("spatial.motion.lead"),
                position
            )
        }
    }

    package static func slitPositionParameterLabel(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spatial.position.pan")
        case .motion:
            return PhaslitL10n.string("spatial.position.motion")
        }
    }

    package static func slitPositionResetTitle(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spatial.reset.center")
        case .motion:
            return "0"
        }
    }

    package static func slitPositionResetHelp(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spatial.reset.pan.help")
        case .motion:
            return PhaslitL10n.string("spatial.reset.motion.help")
        }
    }

    package static func horizontalAxisTickLabels(for axis: SpatialSlitAxis) -> [String] {
        switch axis {
        case .space:
            return ["L", "L50", "C", "R50", "R"]
        case .motion:
            return [
                PhaslitL10n.string("spatial.motion.backing"),
                "-0.5",
                "0",
                "+0.5",
                PhaslitL10n.string("spatial.motion.lead"),
            ]
        }
    }

    package static func formatWidth(_ width: Float) -> String {
        String(format: "%.2f", width)
    }

    package static func formatDepth(_ depth: Float) -> String {
        "\(Int((depth * 100.0).rounded()))%"
    }

    package static func formatMakeupGain(_ gainDb: Float) -> String {
        let range = SpatialParameters.makeupGainRange
        let clamped =
            gainDb.isFinite
            ? min(max(gainDb, range.lowerBound), range.upperBound)
            : SpatialParameters.defaultMakeupGainDb
        let rounded = (Double(clamped) * 10.0).rounded() / 10.0
        return String(format: "+%.1f dB", rounded == 0.0 ? 0.0 : rounded)
    }

    package static func frequencyToNormalizedSlider(_ frequencyHz: Float) -> Double {
        guard frequencyHz.isFinite else {
            return 0.0
        }
        let minFreq = Double(SpatialParameters.frequencyRange.lowerBound)
        let maxFreq = Double(SpatialParameters.frequencyRange.upperBound)
        let clamped = min(max(Double(frequencyHz), minFreq), maxFreq)
        let normalized = log10(clamped / minFreq) / log10(maxFreq / minFreq)
        return min(max(normalized, 0.0), 1.0)
    }

    package static func normalizedSliderToFrequency(_ normalized: Double) -> Float {
        guard normalized.isFinite else {
            return SpatialParameters.frequencyRange.lowerBound
        }
        let minFreq = Double(SpatialParameters.frequencyRange.lowerBound)
        let maxFreq = Double(SpatialParameters.frequencyRange.upperBound)
        let clamped = min(max(normalized, 0.0), 1.0)
        let freq = minFreq * pow(maxFreq / minFreq, clamped)
        return min(
            max(Float(freq), SpatialParameters.frequencyRange.lowerBound),
            SpatialParameters.frequencyRange.upperBound
        )
    }

    package static func formatFrequency(_ frequencyHz: Float) -> String {
        let minFreq = SpatialParameters.frequencyRange.lowerBound
        let maxFreq = SpatialParameters.frequencyRange.upperBound
        let clamped = frequencyHz.isFinite ? min(max(frequencyHz, minFreq), maxFreq) : minFreq
        let roundedHz = clamped.rounded()
        if roundedHz < 1_000.0 {
            return "\(Int(roundedHz)) Hz"
        }
        return String(format: "%.1f kHz", Double(clamped) / 1_000.0)
    }

    package static func formatFrequencyFilterSummary(parameters: SpatialParameters) -> String {
        switch (parameters.hpfEnabled, parameters.lpfEnabled) {
        case (false, false):
            return "OFF"
        case (true, false):
            return "HPF \(formatFrequency(parameters.hpfFrequencyHz))"
        case (false, true):
            return "LPF \(formatFrequency(parameters.lpfFrequencyHz))"
        case (true, true):
            let hpf = formatFrequency(parameters.hpfFrequencyHz)
            let lpf = formatFrequency(parameters.lpfFrequencyHz)
            return "HPF \(hpf) / LPF \(lpf)"
        }
    }

    package static func formatSampleRate(_ sampleRate: Double) -> String {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return ""
        }
        let kHz = sampleRate / 1_000.0
        if abs(kHz.rounded() - kHz) < 0.05 {
            return "\(Int(kHz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", kHz)
    }

    package static func formatLatencyMilliseconds(_ seconds: TimeInterval) -> String {
        let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0
        return String(format: "%.1f ms", clamped * 1_000.0)
    }

    package static func formatCompactLatency(_ metrics: AudioLatencyMetrics) -> String {
        let roundedMs = Int((max(0, metrics.primaryLatencySeconds) * 1_000.0).rounded())
        switch metrics {
        case .liveCapture:
            return "+\(roundedMs) ms"
        case .filePlayback:
            return PhaslitL10n.format("latency.compact.filePlayback", roundedMs)
        }
    }

    package static func formatLatencyBreakdown(_ metrics: AudioLatencyMetrics) -> String {
        switch metrics {
        case .liveCapture(let live):
            let totalMs = formatLatencyMilliseconds(live.totalAddedLatencySeconds)
            let dspMs = formatLatencyMilliseconds(live.dspLatencySeconds)
            let pitchShiftMs = formatLatencyMilliseconds(live.pitchShiftLatencySeconds)
            let ioMs = formatLatencyMilliseconds(live.audioIOBufferLatencySeconds)
            let outputMs = formatLatencyMilliseconds(live.outputDeviceLatencySeconds)
            let sourceKind = PhaslitL10n.string(
                live.isMeasured ? "latency.source.measured" : "latency.source.estimated")
            let pitchShiftLine =
                live.isPitchShiftActive
                ? PhaslitL10n.format("latency.breakdown.live.pitchShift", pitchShiftMs)
                : PhaslitL10n.format("latency.breakdown.live.pitchShiftBypassed", pitchShiftMs)
            let ioLine =
                live.ioBufferFrameSize > 0
                ? PhaslitL10n.format(
                    "latency.breakdown.ioBufferWithFrames", ioMs, sourceKind, Int(live.ioBufferFrameSize))
                : PhaslitL10n.format("latency.breakdown.ioBuffer", ioMs, sourceKind)
            return [
                PhaslitL10n.format("latency.breakdown.live.header", totalMs),
                PhaslitL10n.format("latency.breakdown.dsp", String(live.fftSize), dspMs),
                pitchShiftLine,
                ioLine,
                PhaslitL10n.format("latency.breakdown.live.outputRef", outputMs),
            ].joined(separator: "\n")

        case .filePlayback(let file):
            let totalMs = formatLatencyMilliseconds(file.totalOutputLatencySeconds)
            let dspMs = formatLatencyMilliseconds(file.dspLatencySeconds)
            let timePitchMs = formatLatencyMilliseconds(file.timePitchLatencySeconds)
            let outputMs = formatLatencyMilliseconds(file.outputPresentationLatencySeconds)
            let timePitchLine =
                file.isTimePitchActive
                ? PhaslitL10n.format("latency.breakdown.file.timePitch", timePitchMs)
                : PhaslitL10n.format("latency.breakdown.file.timePitchBypassed", timePitchMs)
            return [
                PhaslitL10n.format("latency.breakdown.file.header", totalMs),
                PhaslitL10n.format("latency.breakdown.dsp", String(file.fftSize), dspMs),
                timePitchLine,
                PhaslitL10n.format("latency.breakdown.file.outputPresentation", outputMs),
            ].joined(separator: "\n")
        }
    }

    package static func formatFFTPresetLabel(_ preset: DSPFFTPreset) -> String {
        switch preset {
        case .standard:
            return PhaslitL10n.string("fftPreset.standard")
        case .lowLatency:
            return PhaslitL10n.string("fftPreset.lowLatency")
        }
    }

    package static func formatFFTPresetHelp(preset: DSPFFTPreset, sampleRate: Double) -> String {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        let rateLabel = formatSampleRate(validRate)
        let standardMs = formatLatencyMilliseconds(DSPFFTPreset.standard.latencySeconds(at: validRate))
        let lowLatencyMs = formatLatencyMilliseconds(DSPFFTPreset.lowLatency.latencySeconds(at: validRate))
        let currentSummary = PhaslitL10n.string(
            preset == .standard ? "fftPreset.help.currentStandard" : "fftPreset.help.currentLowLatency"
        )
        return [
            PhaslitL10n.string("fftPreset.help.title"),
            PhaslitL10n.format("fftPreset.help.standardLine", standardMs, rateLabel),
            PhaslitL10n.format("fftPreset.help.lowLatencyLine", lowLatencyMs, rateLabel),
            currentSummary,
        ].joined(separator: "\n")
    }

    package static func formatReconfiguredNotice(
        reason: AudioReconfigurationReason,
        outputDevice: AudioOutputDevice
    ) -> String {
        let deviceLabel = formatEffectiveOutputDeviceLabel(outputDevice)
        switch reason {
        case .defaultOutputDeviceChanged, .outputDeviceSelectionChanged:
            return PhaslitL10n.format("notice.reconfigured.outputDeviceChanged", deviceLabel)
        case .outputDeviceDisconnected:
            return PhaslitL10n.format("notice.reconfigured.outputDeviceDisconnected", deviceLabel)
        case .sampleRateChanged:
            return PhaslitL10n.format("notice.reconfigured.sampleRateChanged", deviceLabel)
        case .streamConfigurationChanged:
            return PhaslitL10n.format("notice.reconfigured.streamConfigChanged", deviceLabel)
        case .dspConfigurationChanged:
            return PhaslitL10n.format("notice.reconfigured.dspConfigChanged", deviceLabel)
        }
    }

    package static func formatOutputDeviceFallbackNotice(
        fallbackDevice: AudioOutputDevice
    ) -> String {
        let deviceLabel = formatEffectiveOutputDeviceLabel(fallbackDevice)
        return PhaslitL10n.format("notice.outputDeviceFallback", deviceLabel)
    }

    package static func formatSystemDefaultOutputDeviceLabel(
        defaultDevice: AudioOutputDevice?
    ) -> String {
        if let defaultDevice {
            return PhaslitL10n.format("outputDevice.systemDefaultWithName", defaultDevice.name)
        }
        return PhaslitL10n.string("outputDevice.systemDefault")
    }

    package static func formatOutputDeviceOptionLabel(
        _ device: AudioOutputDevice
    ) -> String {
        if device.sampleRate > 0 {
            return PhaslitL10n.format("outputDevice.optionWithRate", device.name, formatSampleRate(device.sampleRate))
        }
        return device.name
    }

    package static func formatEffectiveOutputDeviceLabel(
        _ device: AudioOutputDevice
    ) -> String {
        if device.sampleRate > 0 {
            return "\(device.name) (\(formatSampleRate(device.sampleRate)))"
        }
        return device.name
    }
}

// MARK: - PhaslitViewModel Forwarding Wrappers

extension PhaslitViewModel {
    package static func formatPlaybackTime(_ time: TimeInterval) -> String {
        PhaslitFormatting.formatPlaybackTime(time)
    }

    package static func formatPrecisePlaybackTime(_ time: TimeInterval) -> String {
        PhaslitFormatting.formatPrecisePlaybackTime(time)
    }

    package static func formatPlaybackRate(_ rate: Float) -> String {
        PhaslitFormatting.formatPlaybackRate(rate)
    }

    package static func formatPitchTransposeValue(semitones: Int) -> String {
        PhaslitFormatting.formatPitchTransposeValue(semitones: semitones)
    }

    package static func formatPitchTranspose(semitones: Int) -> String {
        PhaslitFormatting.formatPitchTranspose(semitones: semitones)
    }

    package static func formatPitchTranspose(_ transpose: PitchTranspose) -> String {
        PhaslitFormatting.formatPitchTranspose(transpose)
    }

    package static func formatPitchTransposeLong(semitones: Int) -> String {
        PhaslitFormatting.formatPitchTransposeLong(semitones: semitones)
    }

    package static func formatPitchTransposeLong(_ transpose: PitchTranspose) -> String {
        PhaslitFormatting.formatPitchTransposeLong(transpose)
    }

    package static func formatChannelSummary(channelCount: Int) -> String {
        PhaslitFormatting.formatChannelSummary(channelCount: channelCount)
    }

    package static func formatFileSummary(_ file: AudioFileMetadata) -> String {
        PhaslitFormatting.formatFileSummary(file)
    }

    package static func formatPan(_ pan: Float) -> String {
        PhaslitFormatting.formatPan(pan)
    }

    package static func formatAxisLabel(_ axis: SpatialSlitAxis) -> String {
        PhaslitFormatting.formatAxisLabel(axis)
    }

    package static func formatPosition(_ position: Float, axis: SpatialSlitAxis) -> String {
        PhaslitFormatting.formatPosition(position, axis: axis)
    }

    package static func horizontalAxisTickLabels(for axis: SpatialSlitAxis) -> [String] {
        PhaslitFormatting.horizontalAxisTickLabels(for: axis)
    }

    package static func formatWidth(_ width: Float) -> String {
        PhaslitFormatting.formatWidth(width)
    }

    package static func formatDepth(_ depth: Float) -> String {
        PhaslitFormatting.formatDepth(depth)
    }

    package static func formatMakeupGain(_ gainDb: Float) -> String {
        PhaslitFormatting.formatMakeupGain(gainDb)
    }

    package static func frequencyToNormalizedSlider(_ frequencyHz: Float) -> Double {
        PhaslitFormatting.frequencyToNormalizedSlider(frequencyHz)
    }

    package static func normalizedSliderToFrequency(_ normalized: Double) -> Float {
        PhaslitFormatting.normalizedSliderToFrequency(normalized)
    }

    package static func formatFrequency(_ frequencyHz: Float) -> String {
        PhaslitFormatting.formatFrequency(frequencyHz)
    }

    package static func formatSampleRate(_ sampleRate: Double) -> String {
        PhaslitFormatting.formatSampleRate(sampleRate)
    }

    package static func formatLatencyMilliseconds(_ seconds: TimeInterval) -> String {
        PhaslitFormatting.formatLatencyMilliseconds(seconds)
    }

    package static func formatCompactLatency(_ metrics: AudioLatencyMetrics) -> String {
        PhaslitFormatting.formatCompactLatency(metrics)
    }

    package static func formatLatencyBreakdown(_ metrics: AudioLatencyMetrics) -> String {
        PhaslitFormatting.formatLatencyBreakdown(metrics)
    }

    package static func formatFFTPresetLabel(_ preset: DSPFFTPreset) -> String {
        PhaslitFormatting.formatFFTPresetLabel(preset)
    }

    package static func formatFFTPresetHelp(preset: DSPFFTPreset, sampleRate: Double) -> String {
        PhaslitFormatting.formatFFTPresetHelp(preset: preset, sampleRate: sampleRate)
    }

    package static func formatReconfiguredNotice(
        reason: AudioReconfigurationReason,
        outputDevice: AudioOutputDevice
    ) -> String {
        PhaslitFormatting.formatReconfiguredNotice(reason: reason, outputDevice: outputDevice)
    }
}
