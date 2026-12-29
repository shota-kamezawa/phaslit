import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture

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
        "\(formatPitchTransposeValue(semitones: semitones)) 半音"
    }

    package static func formatPitchTranspose(_ transpose: PitchTranspose) -> String {
        formatPitchTranspose(semitones: transpose.semitones)
    }

    package static func formatChannelSummary(channelCount: Int) -> String {
        switch channelCount {
        case 1:
            return "モノラル → ステレオ"
        case 2:
            return "ステレオ"
        default:
            return "\(channelCount) ch → ステレオ"
        }
    }

    package static func formatFileSummary(_ file: AudioFileMetadata) -> String {
        [
            file.formatLabel,
            formatSampleRate(file.sampleRate),
            formatChannelSummary(channelCount: file.channelCount),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " ・ ")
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
            return "Space"
        case .motion:
            return "Motion"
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
                return String(format: "Backing -%.2f", abs(position))
            }
            return String(format: "Lead +%.2f", position)
        }
    }

    package static func slitPositionParameterLabel(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return "Pan"
        case .motion:
            return "Motion"
        }
    }

    package static func slitPositionResetTitle(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return "中央"
        case .motion:
            return "0"
        }
    }

    package static func slitPositionResetHelp(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return "Pan を中央（0.00）にリセット"
        case .motion:
            return "Motion 位置を 0（0.00）にリセット"
        }
    }

    package static func horizontalAxisTickLabels(for axis: SpatialSlitAxis) -> [String] {
        switch axis {
        case .space:
            return ["L", "L50", "C", "R50", "R"]
        case .motion:
            return ["Backing", "-0.5", "0", "+0.5", "Lead"]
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
            return "出力遅延 \(roundedMs) ms"
        }
    }

    package static func formatLatencyBreakdown(_ metrics: AudioLatencyMetrics) -> String {
        switch metrics {
        case .liveCapture(let live):
            let totalMs = formatLatencyMilliseconds(live.totalAddedLatencySeconds)
            let dspMs = formatLatencyMilliseconds(live.dspLatencySeconds)
            let pitchShiftMs = formatLatencyMilliseconds(live.pitchShiftLatencySeconds)
            let pitchShiftDetail = live.isPitchShiftActive ? "" : "（バイパス中）"
            let ioMs = formatLatencyMilliseconds(live.audioIOBufferLatencySeconds)
            let outputMs = formatLatencyMilliseconds(live.outputDeviceLatencySeconds)
            let sourceKind = live.isMeasured ? "実測" : "推定"
            let ioDetail: String
            if live.ioBufferFrameSize > 0 {
                ioDetail = "（\(sourceKind) / \(live.ioBufferFrameSize) frames）"
            } else {
                ioDetail = "（\(sourceKind)）"
            }
            return [
                "Phaslit 付加レイテンシー: +\(totalMs)",
                "・DSP (STFT \(live.fftSize)): \(dspMs)",
                "・ピッチシフト (NewTimePitch): \(pitchShiftMs)\(pitchShiftDetail)",
                "・Audio I/O バッファ: \(ioMs)\(ioDetail)",
                "・出力デバイス遅延（参考）: \(outputMs)",
            ].joined(separator: "\n")

        case .filePlayback(let file):
            let totalMs = formatLatencyMilliseconds(file.totalOutputLatencySeconds)
            let dspMs = formatLatencyMilliseconds(file.dspLatencySeconds)
            let timePitchMs = formatLatencyMilliseconds(file.timePitchLatencySeconds)
            let timePitchDetail = file.isTimePitchActive ? "" : "（バイパス中）"
            let outputMs = formatLatencyMilliseconds(file.outputPresentationLatencySeconds)
            return [
                "ファイル再生 出力レイテンシー: \(totalMs)",
                "・DSP (STFT \(file.fftSize)): \(dspMs)",
                "・速度 / ピッチ変換 (TimePitch): \(timePitchMs)\(timePitchDetail)",
                "・出力デバイス提示遅延: \(outputMs)",
            ].joined(separator: "\n")
        }
    }

    package static func formatFFTPresetLabel(_ preset: DSPFFTPreset) -> String {
        switch preset {
        case .standard:
            return "標準 (2048)"
        case .lowLatency:
            return "低遅延 (1024)"
        }
    }

    package static func formatFFTPresetHelp(preset: DSPFFTPreset, sampleRate: Double) -> String {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : StereoSTFTPipeline.defaultSampleRate
        let rateLabel = formatSampleRate(validRate)
        let standardMs = formatLatencyMilliseconds(DSPFFTPreset.standard.latencySeconds(at: validRate))
        let lowLatencyMs = formatLatencyMilliseconds(DSPFFTPreset.lowLatency.latencySeconds(at: validRate))
        let currentSummary =
            preset == .standard
            ? "現在: 標準（周波数分解能重視）"
            : "現在: 低遅延（リアルタイム応答重視）"
        return [
            "STFT FFT サイズ切替（75% オーバーラップ維持）",
            "・標準 (2048 / Hop 512): DSP 遅延 \(standardMs) @ \(rateLabel)",
            "・低遅延 (1024 / Hop 256): DSP 遅延 \(lowLatencyMs) @ \(rateLabel)",
            currentSummary,
        ].joined(separator: "\n")
    }

    package static func formatReconfiguredNotice(
        reason: AudioReconfigurationReason,
        outputDevice: AudioOutputDevice
    ) -> String {
        let rateSuffix: String
        if outputDevice.sampleRate > 0 {
            rateSuffix = "（\(formatSampleRate(outputDevice.sampleRate))）"
        } else {
            rateSuffix = ""
        }

        switch reason {
        case .defaultOutputDeviceChanged, .outputDeviceSelectionChanged:
            return "出力デバイスを「\(outputDevice.name)」\(rateSuffix)へ切り替えました。"
        case .outputDeviceDisconnected:
            return "出力デバイスの切断を検知し、「\(outputDevice.name)」\(rateSuffix)へ再接続しました。"
        case .sampleRateChanged:
            return "サンプルレート変更に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        case .streamConfigurationChanged:
            return "オーディオ構成の変化に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        case .dspConfigurationChanged:
            return "FFT サイズ変更に合わせて「\(outputDevice.name)」\(rateSuffix)で再初期化しました。"
        }
    }

    package static func formatOutputDeviceFallbackNotice(
        fallbackDevice: AudioOutputDevice
    ) -> String {
        let rateSuffix: String
        if fallbackDevice.sampleRate > 0 {
            rateSuffix = "（\(formatSampleRate(fallbackDevice.sampleRate))）"
        } else {
            rateSuffix = ""
        }
        return "指定した出力デバイスが利用できないため、システムデフォルトの「\(fallbackDevice.name)」\(rateSuffix)へ切り替えました。"
    }

    package static func formatSystemDefaultOutputDeviceLabel(
        defaultDevice: AudioOutputDevice?
    ) -> String {
        if let defaultDevice {
            return "システムデフォルト（\(defaultDevice.name)）"
        }
        return "システムデフォルト"
    }

    package static func formatOutputDeviceOptionLabel(
        _ device: AudioOutputDevice
    ) -> String {
        if device.sampleRate > 0 {
            return "\(device.name)（\(formatSampleRate(device.sampleRate))）"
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
