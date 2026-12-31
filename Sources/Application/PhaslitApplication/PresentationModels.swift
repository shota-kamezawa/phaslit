import Foundation
import Observation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitInputMonitor
import PhaslitLocalization

/// Visualization display mode inside the spatial control section.
package enum SpatialVisualizationMode: String, Sendable, Equatable, CaseIterable, Codable {
    case map2D
    case curve1D

    package var label: String {
        switch self {
        case .map2D:
            return PhaslitL10n.string("visualization.mode.map2D")
        case .curve1D:
            return PhaslitL10n.string("visualization.mode.curve1D")
        }
    }
}

/// Non-observable render cache held by the view model so `Canvas` updates never re-trigger SwiftUI body layout.
@MainActor
package final class SpectrumRenderCache {
    package var snapshot: SpatialSpectrumSnapshot
    package private(set) var lastRenderDate: Date?

    package init(configuration: SpatialSpectrumGridConfiguration) {
        self.snapshot = SpatialSpectrumSnapshot.silent(configuration: configuration)
    }

    package func pullLatest(from buffer: SpatialSpectrumBuffer, at renderDate: Date? = nil) {
        if let renderDate {
            lastRenderDate = renderDate
        }
        _ = buffer.readLatest(into: &snapshot)
    }

    package func clear() {
        snapshot = SpatialSpectrumSnapshot.silent(configuration: snapshot.configuration)
    }
}

/// Non-persisted sub-tab selection inside the file playback transport dock.
package enum FilePlaybackDockTab: String, Sendable, Equatable, Hashable, CaseIterable {
    case speedAndKey
    case abLoop

    package var label: String {
        switch self {
        case .speedAndKey:
            return PhaslitL10n.string("filePlayback.tab.speedAndKey")
        case .abLoop:
            return PhaslitL10n.string("filePlayback.tab.abLoop")
        }
    }
}

/// Observable UI state for the file playback section without relying on `@State` macros.
@MainActor
@Observable
package final class FilePlaybackUIState {
    package var isImporterPresented = false
    package var isDropTargeted = false
    package var selectedTab: FilePlaybackDockTab = .speedAndKey

    package init() {}
}

/// Observable popover presentation state for latency badge views without relying on `@State` macros.
@MainActor
@Observable
package final class LatencyBadgeUIState {
    package var isBreakdownPresented = false

    package init() {}
}

package enum PresetActiveSheet: Identifiable, Equatable {
    case saveNew
    case rename(SpatialPreset)
    case manage

    package var id: String {
        switch self {
        case .saveNew:
            return "save-new"
        case .rename(let preset):
            return "rename-\(preset.id)"
        case .manage:
            return "manage"
        }
    }
}

/// Observable UI state backing preset dialogs and management sheets without relying on `@State` macros.
@MainActor
@Observable
package final class PresetUIState {
    package var activeSheet: PresetActiveSheet?
    package var presetPendingDeletion: SpatialPreset?
    package var editorName: String = ""
    package var editorValidationMessage: String?

    package var managerRenamingPreset: SpatialPreset?
    package var managerRenameText: String = ""
    package var managerRenameValidationMessage: String?
    package var managerDeletingPreset: SpatialPreset?

    package init() {}

    package func presentSaveNew() {
        editorName = ""
        editorValidationMessage = nil
        activeSheet = .saveNew
    }

    package func presentRename(_ preset: SpatialPreset) {
        editorName = preset.name
        editorValidationMessage = nil
        activeSheet = .rename(preset)
    }

    package func presentManager() {
        managerRenamingPreset = nil
        managerRenameText = ""
        managerRenameValidationMessage = nil
        managerDeletingPreset = nil
        activeSheet = .manage
    }

    package func dismissActiveSheet() {
        activeSheet = nil
        editorValidationMessage = nil
    }

    package func beginManagerRename(_ preset: SpatialPreset) {
        managerRenameText = preset.name
        managerRenameValidationMessage = nil
        managerRenamingPreset = preset
    }

    package func dismissManagerRename() {
        managerRenamingPreset = nil
        managerRenameValidationMessage = nil
    }
}

/// Presentation-layer descriptor for a live capture audio source option.
package struct CaptureSourceOption: Identifiable, Hashable, Sendable {
    package let id: String
    package let label: String
    package let isSystemAudio: Bool
    package let isOrphaned: Bool

    package init(id: String, label: String, isSystemAudio: Bool, isOrphaned: Bool = false) {
        self.id = id
        self.label = label
        self.isSystemAudio = isSystemAudio
        self.isOrphaned = isOrphaned
    }
}

/// Presentation-layer descriptor for a selectable audio output device option.
package struct OutputDeviceOption: Identifiable, Hashable, Sendable {
    package let id: String
    package let label: String
    package let isSystemDefaultOption: Bool
    package let isOrphaned: Bool

    package init(
        id: String,
        label: String,
        isSystemDefaultOption: Bool = false,
        isOrphaned: Bool = false
    ) {
        self.id = id
        self.label = label
        self.isSystemDefaultOption = isSystemDefaultOption
        self.isOrphaned = isOrphaned
    }
}

/// Single label/value row displayed inside a latency breakdown popover.
package struct LatencyBreakdownRow: Identifiable, Equatable, Sendable {
    package let id: String
    package let label: String
    package let value: String
    package let isSecondary: Bool

    package init(id: String, label: String, value: String, isSecondary: Bool = false) {
        self.id = id
        self.label = label
        self.value = value
        self.isSecondary = isSecondary
    }
}

/// Presentation-layer model for latency badges, tooltips, and breakdown popovers across all audio modes.
package struct LatencyBadgePresentation: Equatable, Sendable {
    package let compactText: String
    package let tooltipText: String
    package let popoverTitle: String
    package let headlineValue: String
    package let primaryRows: [LatencyBreakdownRow]
    package let secondaryRow: LatencyBreakdownRow?
    package let footnote: String?
    package let popoverWidth: Double

    package init(
        compactText: String,
        tooltipText: String,
        popoverTitle: String,
        headlineValue: String,
        primaryRows: [LatencyBreakdownRow],
        secondaryRow: LatencyBreakdownRow? = nil,
        footnote: String? = nil,
        popoverWidth: Double = 280
    ) {
        self.compactText = compactText
        self.tooltipText = tooltipText
        self.popoverTitle = popoverTitle
        self.headlineValue = headlineValue
        self.primaryRows = primaryRows
        self.secondaryRow = secondaryRow
        self.footnote = footnote
        self.popoverWidth = popoverWidth
    }

    package init(audioLatency metrics: AudioLatencyMetrics) {
        let compact = PhaslitFormatting.formatCompactLatency(metrics)
        let tooltip = PhaslitFormatting.formatLatencyBreakdown(metrics)
        switch metrics {
        case .liveCapture(let live):
            let kind = PhaslitL10n.string(live.isMeasured ? "latency.source.measured" : "latency.source.estimated")
            let ioLabel: String
            if live.ioBufferFrameSize > 0 {
                ioLabel = PhaslitL10n.format("latency.row.ioBufferWithFrames", kind, Int(live.ioBufferFrameSize))
            } else {
                ioLabel = PhaslitL10n.format("latency.row.ioBuffer", kind)
            }
            self.init(
                compactText: compact,
                tooltipText: tooltip,
                popoverTitle: PhaslitL10n.string("latency.popover.live.title"),
                headlineValue: "+\(PhaslitFormatting.formatLatencyMilliseconds(live.totalAddedLatencySeconds))",
                primaryRows: [
                    LatencyBreakdownRow(
                        id: "dsp",
                        label: PhaslitL10n.format("latency.row.dsp", String(live.fftSize)),
                        value: PhaslitFormatting.formatLatencyMilliseconds(live.dspLatencySeconds)
                    ),
                    LatencyBreakdownRow(
                        id: "pitch-shift",
                        label: PhaslitL10n.string(
                            live.isPitchShiftActive
                                ? "latency.row.pitchShift"
                                : "latency.row.pitchShiftBypassed"
                        ),
                        value: PhaslitFormatting.formatLatencyMilliseconds(live.pitchShiftLatencySeconds),
                        isSecondary: !live.isPitchShiftActive
                    ),
                    LatencyBreakdownRow(
                        id: "io-buffer",
                        label: ioLabel,
                        value: PhaslitFormatting.formatLatencyMilliseconds(live.audioIOBufferLatencySeconds)
                    ),
                ],
                secondaryRow: LatencyBreakdownRow(
                    id: "output-device",
                    label: PhaslitL10n.string("latency.row.outputDeviceRef"),
                    value: PhaslitFormatting.formatLatencyMilliseconds(live.outputDeviceLatencySeconds),
                    isSecondary: true
                ),
                footnote: PhaslitL10n.string("latency.popover.live.footnote"),
                popoverWidth: 280
            )
        case .filePlayback(let file):
            self.init(
                compactText: compact,
                tooltipText: tooltip,
                popoverTitle: PhaslitL10n.string("latency.popover.file.title"),
                headlineValue: PhaslitFormatting.formatLatencyMilliseconds(file.totalOutputLatencySeconds),
                primaryRows: [
                    LatencyBreakdownRow(
                        id: "dsp",
                        label: PhaslitL10n.format("latency.row.dsp", String(file.fftSize)),
                        value: PhaslitFormatting.formatLatencyMilliseconds(file.dspLatencySeconds)
                    ),
                    LatencyBreakdownRow(
                        id: "time-pitch",
                        label: PhaslitL10n.string(
                            file.isTimePitchActive
                                ? "latency.row.timePitch"
                                : "latency.row.timePitchBypassed"
                        ),
                        value: PhaslitFormatting.formatLatencyMilliseconds(file.timePitchLatencySeconds),
                        isSecondary: !file.isTimePitchActive
                    ),
                    LatencyBreakdownRow(
                        id: "output-presentation",
                        label: PhaslitL10n.string("latency.row.outputPresentation"),
                        value: PhaslitFormatting.formatLatencyMilliseconds(file.outputPresentationLatencySeconds)
                    ),
                ],
                secondaryRow: nil,
                footnote: nil,
                popoverWidth: 280
            )
        }
    }

    package init(inputMonitorLatency metrics: InputMonitorLatencyMetrics) {
        let kind = PhaslitL10n.string(metrics.isMeasured ? "latency.source.measured" : "latency.source.estimated")
        let ioLabel: String
        if metrics.ioBufferFrameSize > 0 {
            ioLabel = PhaslitL10n.format("latency.row.ioBufferWithFrames", kind, Int(metrics.ioBufferFrameSize))
        } else {
            ioLabel = PhaslitL10n.format("latency.row.ioBuffer", kind)
        }
        let topology = PhaslitL10n.string(
            metrics.isAggregateDevice ? "latency.topology.privateAggregate" : "latency.topology.singleDevice"
        )
        let topologySummary =
            metrics.sampleRate > 0
            ? "\(topology) (\(PhaslitFormatting.formatSampleRate(metrics.sampleRate)))"
            : topology

        self.init(
            compactText: InputMonitorViewModel.formatCompactLatency(metrics),
            tooltipText: InputMonitorViewModel.formatLatencyBreakdown(metrics),
            popoverTitle: PhaslitL10n.string("latency.popover.inputMonitor.title"),
            headlineValue: InputMonitorViewModel.formatLatencyMilliseconds(metrics.totalRoundTripLatencySeconds),
            primaryRows: [
                LatencyBreakdownRow(
                    id: "input-device",
                    label: PhaslitL10n.string("latency.row.inputDeviceAD"),
                    value: InputMonitorViewModel.formatLatencyMilliseconds(metrics.inputDeviceLatencySeconds)
                ),
                LatencyBreakdownRow(
                    id: "io-buffer",
                    label: ioLabel,
                    value: InputMonitorViewModel.formatLatencyMilliseconds(metrics.audioIOBufferLatencySeconds)
                ),
                LatencyBreakdownRow(
                    id: "output-device",
                    label: PhaslitL10n.string("latency.row.outputDeviceDA"),
                    value: InputMonitorViewModel.formatLatencyMilliseconds(metrics.outputDeviceLatencySeconds)
                ),
            ],
            secondaryRow: LatencyBreakdownRow(
                id: "topology",
                label: PhaslitL10n.string("latency.row.topology"),
                value: topologySummary,
                isSecondary: true
            ),
            footnote: PhaslitL10n.string("latency.popover.inputMonitor.footnote"),
            popoverWidth: 286
        )
    }
}

/// Presentation-layer descriptor for a selectable hardware audio input device.
package struct InputMonitorDeviceOption: Identifiable, Hashable, Sendable {
    package let id: String
    package let label: String

    package init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// Presentation-layer descriptor for an input monitor channel routing option.
package struct InputMonitorChannelOption: Identifiable, Hashable, Sendable {
    package let id: String
    package let displayName: String

    package init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// Presentation-layer descriptor for an input monitor buffer size option.
package struct InputMonitorBufferSizeOption: Identifiable, Hashable, Sendable {
    package let id: UInt32
    package let label: String

    package init(id: UInt32, label: String) {
        self.id = id
        self.label = label
    }
}

/// Presentation-layer snapshot of hardware input monitor meter levels.
package struct InputMonitorLevelDisplay: Equatable, Sendable {
    package let rms: Float
    package let peak: Float
    package let peakDecibels: Float
    package let isClipping: Bool

    package init(rms: Float, peak: Float, peakDecibels: Float, isClipping: Bool) {
        self.rms = rms
        self.peak = peak
        self.peakDecibels = peakDecibels
        self.isClipping = isClipping
    }

    package init(snapshot: InputMonitorLevelSnapshot) {
        self.init(
            rms: snapshot.rms,
            peak: snapshot.peak,
            peakDecibels: snapshot.peakDecibels,
            isClipping: snapshot.isClipping
        )
    }
}

/// Pure math and formatting helpers for rendering hardware input level meters.
package enum InputMonitorLevelMeterMath {
    package static let floorDecibels: Float = -60.0
    package static let warningThresholdNormalized: Double = 0.72
    package static let clipThresholdNormalized: Double = 0.92

    /// Maps linear amplitude (`0.0...1.0+`) to a `[0.0, 1.0]` dBFS meter fill fraction.
    package static func normalizedLevel(linear: Float) -> Double {
        guard linear.isFinite, linear > 0 else {
            return 0.0
        }
        let decibels = InputMonitorLevelSnapshot.linearToDecibels(linear, floorDecibels: floorDecibels)
        let span = -Double(floorDecibels)
        guard span > 0 else {
            return 0.0
        }
        let normalized = (Double(decibels) - Double(floorDecibels)) / span
        return min(max(normalized, 0.0), 1.0)
    }

    /// Formats the combined peak level in dBFS for compact meter readouts.
    package static func formatPeakDecibels(_ snapshot: InputMonitorLevelSnapshot, isRunning: Bool) -> String {
        formatPeakDecibels(InputMonitorLevelDisplay(snapshot: snapshot), isRunning: isRunning)
    }

    /// Formats the combined peak level in dBFS from a presentation-layer level display snapshot.
    package static func formatPeakDecibels(_ display: InputMonitorLevelDisplay, isRunning: Bool) -> String {
        guard isRunning, display.peak > 0 else {
            return "-∞ dB"
        }
        if display.isClipping || display.peakDecibels >= -0.05 {
            return "0.0 dB"
        }
        let clamped = max(floorDecibels, display.peakDecibels)
        return String(format: "%.1f dB", clamped)
    }
}
