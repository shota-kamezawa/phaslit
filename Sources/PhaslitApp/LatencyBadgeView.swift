import Observation
import PhaslitAudio
import SwiftUI

/// Observable popover presentation state for `LatencyBadgeView` without relying on `@State` macros.
@MainActor
@Observable
final class LatencyBadgeUIState {
    var isBreakdownPresented = false
}

/// Compact latency badge showing headline latency (e.g. `+66 ms` or `出力遅延 44 ms`) with both
/// hover tooltip (`.help`) and click popover breakdown details.
struct LatencyBadgeView: View {
    let metrics: AudioLatencyMetrics
    @Bindable var uiState: LatencyBadgeUIState

    var body: some View {
        Button {
            uiState.isBreakdownPresented.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.caption2)
                Text(PhaslitViewModel.formatCompactLatency(metrics))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(PhaslitViewModel.formatLatencyBreakdown(metrics))
        .popover(isPresented: $uiState.isBreakdownPresented, arrowEdge: .bottom) {
            breakdownPopoverContent
        }
    }

    @ViewBuilder
    private var breakdownPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch metrics {
            case .liveCapture(let live):
                HStack(alignment: .firstTextBaseline) {
                    Text("Phaslit 付加レイテンシー")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 12)
                    Text("+\(PhaslitViewModel.formatLatencyMilliseconds(live.totalAddedLatencySeconds))")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    breakdownRow(
                        label: "DSP (STFT \(live.fftSize))",
                        value: PhaslitViewModel.formatLatencyMilliseconds(live.dspLatencySeconds)
                    )
                    breakdownRow(
                        label: liveIOBufferLabel(live),
                        value: PhaslitViewModel.formatLatencyMilliseconds(live.audioIOBufferLatencySeconds)
                    )
                }

                Divider()

                breakdownRow(
                    label: "出力デバイス遅延（参考）",
                    value: PhaslitViewModel.formatLatencyMilliseconds(live.outputDeviceLatencySeconds),
                    isSecondary: true
                )

                Text("通常再生にも発生する出力デバイス遅延は付加レイテンシーに含まれません。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

            case .filePlayback(let file):
                HStack(alignment: .firstTextBaseline) {
                    Text("出力レイテンシー")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 12)
                    Text(PhaslitViewModel.formatLatencyMilliseconds(file.totalOutputLatencySeconds))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    breakdownRow(
                        label: "DSP (STFT \(file.fftSize))",
                        value: PhaslitViewModel.formatLatencyMilliseconds(file.dspLatencySeconds)
                    )
                    breakdownRow(
                        label: file.isTimePitchActive ? "速度変換 (TimePitch)" : "速度変換（バイパス中）",
                        value: PhaslitViewModel.formatLatencyMilliseconds(file.timePitchLatencySeconds),
                        isSecondary: !file.isTimePitchActive
                    )
                    breakdownRow(
                        label: "出力デバイス提示遅延",
                        value: PhaslitViewModel.formatLatencyMilliseconds(file.outputPresentationLatencySeconds)
                    )
                }
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func liveIOBufferLabel(_ live: LiveCaptureLatencyMetrics) -> String {
        let kind = live.isMeasured ? "実測" : "推定"
        if live.ioBufferFrameSize > 0 {
            return "Audio I/O バッファ（\(kind) / \(live.ioBufferFrameSize) frames）"
        }
        return "Audio I/O バッファ（\(kind)）"
    }

    private func breakdownRow(label: String, value: String, isSecondary: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(isSecondary ? .secondary : .primary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(isSecondary ? .secondary : .primary)
        }
    }
}
