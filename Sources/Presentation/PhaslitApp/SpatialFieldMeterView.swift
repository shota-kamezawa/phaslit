import Foundation
import PhaslitDSP
import SwiftUI

/// Compact visual preview of the stereo spatial soft-mask curve across L (-1.0) to R (+1.0).
///
/// Renders purely from the current `SpatialParameters` without touching the audio thread.
struct SpatialFieldMeterView: View {
    let parameters: SpatialParameters
    let isRunning: Bool
    let onResetPan: () -> Void

    nonisolated private static let ln2: Double = 0.6931471805599453
    private static let curveSamples = 96

    var body: some View {
        VStack(spacing: 4) {
            Canvas { context, size in
                drawField(in: &context, size: size)
            }
            .frame(height: 44)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.separator.opacity(0.5), lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                if parameters.bypass {
                    Text("BYPASS")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                onResetPan()
            }
            .help("ダブルクリックで Pan を中央（0.00）にリセット")

            HStack {
                Text("L")
                Spacer()
                Text("C")
                Spacer()
                Text("R")
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
        }
    }

    private func drawField(in context: inout GraphicsContext, size: CGSize) {
        let insetX: CGFloat = 6
        let topPad: CGFloat = 6
        let bottomPad: CGFloat = 5
        let plotWidth = max(1, size.width - insetX * 2)
        let plotHeight = max(1, size.height - topPad - bottomPad)

        // Subtle center guide line.
        let centerX = insetX + plotWidth * 0.5
        var centerGuide = Path()
        centerGuide.move(to: CGPoint(x: centerX, y: topPad))
        centerGuide.addLine(to: CGPoint(x: centerX, y: size.height - bottomPad))
        context.stroke(
            centerGuide,
            with: .color(.secondary.opacity(0.3)),
            style: StrokeStyle(lineWidth: 1, dash: [2, 2])
        )

        let curveColor = activeCurveColor
        var strokePath = Path()
        var fillPath = Path()

        let baseY = size.height - bottomPad
        fillPath.move(to: CGPoint(x: insetX, y: baseY))

        for step in 0...Self.curveSamples {
            let fraction = Double(step) / Double(Self.curveSamples)
            let panPosition = fraction * 2.0 - 1.0
            let gain = parameters.bypass ? 1.0 : Self.maskGain(at: panPosition, parameters: parameters)
            let x = insetX + CGFloat(fraction) * plotWidth
            let y = baseY - CGFloat(gain) * plotHeight
            let point = CGPoint(x: x, y: y)

            if step == 0 {
                strokePath.move(to: point)
            } else {
                strokePath.addLine(to: point)
            }
            fillPath.addLine(to: point)
        }

        fillPath.addLine(to: CGPoint(x: insetX + plotWidth, y: baseY))
        fillPath.closeSubpath()

        context.fill(fillPath, with: .color(curveColor.opacity(parameters.bypass ? 0.1 : 0.22)))
        context.stroke(
            strokePath,
            with: .color(curveColor.opacity(parameters.bypass ? 0.5 : 0.95)),
            style: StrokeStyle(
                lineWidth: 1.75,
                lineCap: .round,
                lineJoin: .round,
                dash: parameters.bypass ? [4, 3] : []
            )
        )

        // Target pan position marker.
        let panFraction = CGFloat((Double(parameters.pan) + 1.0) * 0.5)
        let markerX = insetX + panFraction * plotWidth
        var markerPath = Path()
        markerPath.move(to: CGPoint(x: markerX, y: topPad - 1))
        markerPath.addLine(to: CGPoint(x: markerX, y: baseY + 1))
        context.stroke(
            markerPath,
            with: .color(curveColor.opacity(parameters.bypass ? 0.45 : 0.9)),
            lineWidth: 1.5
        )
    }

    private var activeCurveColor: Color {
        if parameters.bypass {
            return .orange
        }
        if !isRunning {
            return .secondary
        }
        switch parameters.mode {
        case .isolate:
            return .accentColor
        case .cut:
            return .pink
        }
    }

    /// Evaluates the same Gaussian soft-mask gain curve used by `SpatialIsolationProcessor`
    /// for in-phase sources located at `panPosition` in `[-1.0, +1.0]`.
    nonisolated static func maskGain(at panPosition: Double, parameters: SpatialParameters) -> Double {
        let halfWidth = max(Double(SpatialParameters.widthRange.lowerBound) * 0.5, Double(parameters.width) * 0.5)
        let distance = abs(panPosition - Double(parameters.pan))
        let softMask = exp((-ln2 / (halfWidth * halfWidth)) * distance * distance)
        let attenuation: Double
        switch parameters.mode {
        case .isolate:
            attenuation = 1.0 - softMask
        case .cut:
            attenuation = softMask
        }
        return min(max(1.0 - Double(parameters.depth) * attenuation, 0.0), 1.0)
    }
}
