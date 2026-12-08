import PhaslitApplication
import PhaslitDSP
import SwiftUI

/// Compact, reusable semitone pitch-transposition control (±12 semitones in 1-semitone steps).
///
/// Designed to be embedded in both local file playback and live capture sections without coupling
/// to a specific audio engine or mode.
struct TransposeControlView: View {
    let transpose: PitchTranspose
    let isEnabled: Bool
    let onChange: (PitchTranspose) -> Void
    let onStep: (Int) -> Void
    let onReset: () -> Void

    init(
        transpose: PitchTranspose,
        isEnabled: Bool = true,
        onChange: @escaping (PitchTranspose) -> Void,
        onStep: @escaping (Int) -> Void,
        onReset: @escaping () -> Void
    ) {
        self.transpose = transpose
        self.isEnabled = isEnabled
        self.onChange = onChange
        self.onStep = onStep
        self.onReset = onReset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Label("トランスポーズ", systemImage: "tuningfork")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                Button {
                    onStep(-PitchTranspose.stepSemitones)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || !transpose.canDecrease)
                .help("1 半音下げる")

                Text(PhaslitViewModel.formatPitchTranspose(transpose))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(transpose.isDefault ? .primary : Color.accentColor)
                    .frame(minWidth: 52, alignment: .center)

                Button {
                    onStep(PitchTranspose.stepSemitones)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || !transpose.canIncrease)
                .help("1 半音上げる")

                Button("0") {
                    onReset()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || transpose.isDefault)
                .help("トランスポーズを 0 半音にリセット")
            }

            Slider(
                value: sliderBinding,
                in: Double(PitchTranspose.minSemitones)...Double(PitchTranspose.maxSemitones),
                step: Double(PitchTranspose.stepSemitones)
            )
            .controlSize(.small)
            .disabled(!isEnabled)
            .accessibilityLabel("トランスポーズ")
            .accessibilityValue(PhaslitViewModel.formatPitchTranspose(transpose))
        }
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(transpose.semitones) },
            set: { newValue in
                let next = PitchTranspose(semitones: Int(newValue.rounded()))
                if next != transpose {
                    onChange(next)
                }
            }
        )
    }
}
