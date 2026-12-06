import Foundation
import PhaslitCoreAudioHAL
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture

// MARK: - PhaslitViewModel Presentation Bridge

extension PhaslitViewModel {
    package static var playbackSpeedMinRate: Float {
        AudioFilePlaybackSpeed.minRate
    }

    package static var playbackSpeedMaxRate: Float {
        AudioFilePlaybackSpeed.maxRate
    }

    package static var playbackSpeedStep: Float {
        AudioFilePlaybackSpeed.step
    }

    package static var playbackSpeedRange: ClosedRange<Float> {
        AudioFilePlaybackSpeed.range
    }

    package static var playbackSpeedPresets: [Float] {
        AudioFilePlaybackSpeed.presets
    }

    package var isFilePlaying: Bool {
        filePlaybackState.isPlaying
    }

    package var hasLoadedAudioFile: Bool {
        loadedAudioFile != nil
    }

    package var hasAnyLoopPoint: Bool {
        loopState.hasAnyPoint
    }

    package var loadedFileName: String? {
        loadedAudioFile?.fileName
    }

    package var loadedFileSummary: String? {
        loadedAudioFile.map(Self.formatFileSummary)
    }

    package var latencyPresentation: LatencyBadgePresentation? {
        latencyMetrics.map(LatencyBadgePresentation.init(audioLatency:))
    }

    /// Stable selection identifier for the currently chosen live capture source.
    package var selectedSourceOptionID: String {
        Self.sourceOptionID(for: selectedSource)
    }

    /// Presentation-ready system audio source option.
    package var systemAudioSourceOption: CaptureSourceOption {
        CaptureSourceOption(
            id: Self.systemAudioSourceOptionID,
            label: AudioCaptureSource.systemAudio.displayName,
            isSystemAudio: true
        )
    }

    /// Presentation-ready selectable process source options (excluding orphaned selection).
    package var processSourceOptions: [CaptureSourceOption] {
        processes.map { process in
            CaptureSourceOption(
                id: Self.processSourceOptionID(for: process),
                label: process.isRunningOutput ? "\(process.name)（再生中）" : process.name,
                isSystemAudio: false
            )
        }
    }

    /// Presentation-ready orphaned selection option when the currently selected process is no longer listed.
    package var orphanedSourceOption: CaptureSourceOption? {
        orphanedSelectedProcess.map { process in
            CaptureSourceOption(
                id: Self.processSourceOptionID(for: process),
                label: "\(process.name)（リスト外）",
                isSystemAudio: false,
                isOrphaned: true
            )
        }
    }

    /// Selects a live capture source from its presentation option identifier.
    package func selectSource(optionID: String) {
        if optionID == Self.systemAudioSourceOptionID {
            selectSource(.systemAudio)
            return
        }
        if let matched = processes.first(where: { Self.processSourceOptionID(for: $0) == optionID }) {
            selectSource(.process(matched))
            return
        }
        if let orphaned = orphanedSelectedProcess, Self.processSourceOptionID(for: orphaned) == optionID {
            selectSource(.process(orphaned))
        }
    }

    private static let systemAudioSourceOptionID = "system"

    private static func processSourceOptionID(for process: AudioProcess) -> String {
        "process:\(process.id):\(process.pid)"
    }

    private static func sourceOptionID(for source: AudioCaptureSource) -> String {
        switch source {
        case .systemAudio:
            return systemAudioSourceOptionID
        case .process(let process):
            return processSourceOptionID(for: process)
        }
    }
}

// MARK: - InputMonitorViewModel Presentation Bridge

extension InputMonitorViewModel {
    package static var gainRange: ClosedRange<Float> {
        InputMonitorParameters.gainRange
    }

    package var deviceOptions: [InputMonitorDeviceOption] {
        inputDevices.map { device in
            InputMonitorDeviceOption(
                id: device.uid,
                label: Self.formatDeviceLabel(device)
            )
        }
    }

    package var resolvedSelectedInputDeviceUID: String {
        selectedInputDevice?.uid ?? ""
    }

    package var channelOptions: [InputMonitorChannelOption] {
        availableChannelRoutings.map { routing in
            InputMonitorChannelOption(
                id: routing.id,
                displayName: routing.displayName
            )
        }
    }

    package var selectedChannelOptionID: String {
        let options = availableChannelRoutings
        if options.contains(channelRouting) {
            return channelRouting.id
        }
        return (options.first ?? .default).id
    }

    package func selectChannelOption(id: String) {
        if let matched = availableChannelRoutings.first(where: { $0.id == id }) {
            selectChannelRouting(matched)
        }
    }

    package static var bufferSizeOptions: [InputMonitorBufferSizeOption] {
        InputMonitorBufferSize.allCases.map { size in
            InputMonitorBufferSizeOption(
                id: size.rawValue,
                label: formatBufferSizeChipLabel(size)
            )
        }
    }

    package var selectedBufferSizeFrames: UInt32 {
        selectedBufferSize.rawValue
    }

    package func selectBufferSize(frames: UInt32) {
        if let size = InputMonitorBufferSize(rawValue: frames) {
            selectBufferSize(size)
        }
    }

    package var levelDisplay: InputMonitorLevelDisplay {
        InputMonitorLevelDisplay(snapshot: levelSnapshot)
    }

    package var latencyPresentation: LatencyBadgePresentation? {
        effectiveLatencyMetrics.map(LatencyBadgePresentation.init(inputMonitorLatency:))
    }

    package var inactiveBufferEstimateText: String {
        let rate = selectedInputDevice?.sampleRate ?? 0
        let resolvedRate = rate > 0 ? rate : 48_000.0
        let singleBufferMs = bufferSize.durationSeconds(atSampleRate: resolvedRate) * 1_000.0
        let rateLabel = PhaslitFormatting.formatSampleRate(resolvedRate)
        return String(format: "%u samples（1バッファ %.1f ms @ %@）", bufferSize.rawValue, singleBufferMs, rateLabel)
    }
}
