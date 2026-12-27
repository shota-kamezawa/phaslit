import PhaslitApplication
import PhaslitDSP
import SwiftUI

/// Compact, reusable semitone pitch-transposition control (±12 semitones in 1-semitone steps).
///
/// Designed to be embedded in both local file playback and live capture sections without coupling
/// to a specific audio engine or mode.
struct TransposeControlView: View {
    let transpose: PitchTranspose
    let isTransposeEnabled: Bool
    let isEnabled: Bool
    let onToggleEnabled: (Bool) -> Void
    let onChange: (PitchTranspose) -> Void
    let onStep: (Int) -> Void
    let onReset: () -> Void

    init(
        transpose: PitchTranspose,
        isTransposeEnabled: Bool = false,
        isEnabled: Bool = true,
        onToggleEnabled: @escaping (Bool) -> Void,
        onChange: @escaping (PitchTranspose) -> Void,
        onStep: @escaping (Int) -> Void,
        onReset: @escaping () -> Void
    ) {
        self.transpose = transpose
        self.isTransposeEnabled = isTransposeEnabled
        self.isEnabled = isEnabled
        self.onToggleEnabled = onToggleEnabled
        self.onChange = onChange
        self.onStep = onStep
        self.onReset = onReset
    }

    var body: some View {
        let formattedValue = PhaslitViewModel.formatPitchTranspose(transpose)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Label("トランスポーズ", systemImage: "tuningfork")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(isTransposeEnabled ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: DesignTokens.Spacing.xxs)

                Button {
                    onStep(-PitchTranspose.stepSemitones)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || !transpose.canDecrease)
                .opacity(isTransposeEnabled ? 1.0 : 0.75)
                .help("1 半音下げる（OFF 中は自動で ON）")

                Text(formattedValue)
                    .font(DesignTokens.Typography.numericCaption.weight(.medium))
                    .foregroundStyle(isTransposeEnabled ? Color.accentColor : .secondary)
                    .frame(minWidth: DesignTokens.Typography.NumericMinWidth.semitone, alignment: .center)

                Button {
                    onStep(PitchTranspose.stepSemitones)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || !transpose.canIncrease)
                .opacity(isTransposeEnabled ? 1.0 : 0.75)
                .help("1 半音上げる（OFF 中は自動で ON）")

                Button("0") {
                    onReset()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!isEnabled || transpose.isDefault)
                .opacity(isTransposeEnabled ? 1.0 : 0.75)
                .help("半音数を 0 にリセット（ON/OFF 状態は維持）")

                Toggle("トランスポーズ", isOn: enabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(!isEnabled)
                    .help(Self.toggleHelpText(transpose: transpose, isTransposeEnabled: isTransposeEnabled))
                    .accessibilityLabel("トランスポーズの有効／無効")
            }

            Slider(
                value: sliderBinding,
                in: Double(PitchTranspose.minSemitones)...Double(PitchTranspose.maxSemitones),
                step: Double(PitchTranspose.stepSemitones)
            )
            .controlSize(.small)
            .disabled(!isEnabled)
            .opacity(isTransposeEnabled ? 1.0 : 0.55)
            .accessibilityLabel("トランスポーズ")
            .accessibilityValue(isTransposeEnabled ? "\(formattedValue)（有効）" : "\(formattedValue)（無効）")
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { isTransposeEnabled },
            set: { newValue in
                if newValue != isTransposeEnabled {
                    onToggleEnabled(newValue)
                }
            }
        )
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(transpose.semitones) },
            set: { newValue in
                let next = PitchTranspose(semitones: Int(newValue.rounded()))
                if next != transpose || !isTransposeEnabled {
                    onChange(next)
                }
            }
        )
    }

    static func toggleHelpText(transpose: PitchTranspose, isTransposeEnabled: Bool) -> String {
        if isTransposeEnabled {
            return "トランスポーズを無効にする（ピッチシフトをバイパス）"
        }
        if transpose.isDefault {
            return "トランスポーズを有効にする（0 半音のままピッチシフト処理を維持）"
        }
        return "トランスポーズを有効にする（\(PhaslitViewModel.formatPitchTranspose(transpose))を適用）"
    }
}
