import Foundation
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
import SwiftUI

/// Visual preview of the stereo spatial soft-mask curve across L (-1.0) to R (+1.0),
/// sharing the same dark plot surface and sizing contract as `SpatialSpectrumMapView`.
///
/// Renders purely from the current `SpatialParameters` without touching the audio thread.
struct SpatialFieldMeterView: View {
    let parameters: SpatialParameters
    let isRunning: Bool
    let onResetPan: () -> Void
    var minPlotHeight: CGFloat = MainWindowLayoutMetrics.spectrumMapMinHeight
    var expandsVertically: Bool = false

    nonisolated private static let ln2: Double = 0.6931471805599453
    private static let curveSamples = 96

    static func horizontalAxisLabels(for axis: SpatialSlitAxis) -> [String] {
        PhaslitFormatting.horizontalAxisTickLabels(for: axis)
    }

    static func interactionHelpText(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spectrum.curve.help.space")
        case .motion:
            return PhaslitL10n.string("spectrum.curve.help.motion")
        }
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.xxs) {
            Canvas { context, size in
                drawField(in: &context, size: size)
            }
            .frame(
                minHeight: minPlotHeight,
                idealHeight: MainWindowLayoutMetrics.spectrumMapCompactHeight,
                maxHeight: expandsVertically ? .infinity : minPlotHeight
            )
            .background(
                DesignTokens.Surface.plot,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.plot)
                    .strokeBorder(.separator.opacity(0.5), lineWidth: DesignTokens.Radius.borderWidth)
            )
            .overlay(alignment: .topTrailing) {
                if parameters.bypass {
                    Text(PhaslitL10n.string("spectrum.bypassBadge"))
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Status.bypass.opacity(0.85), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
                        }
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                onResetPan()
            }
            .reportMainWindowLayoutFrame("spectrumPlotArea")
            .help(Self.interactionHelpText(for: parameters.axis))

            HorizontalAxisTicksView(labels: Self.horizontalAxisLabels(for: parameters.axis))
                .padding(.horizontal, 10)
        }
    }

    private func drawField(in context: inout GraphicsContext, size: CGSize) {
        let insetX: CGFloat = 10
        let topPad: CGFloat = 12
        let bottomPad: CGFloat = 10
        let plotWidth = max(1, size.width - insetX * 2)
        let plotHeight = max(1, size.height - topPad - bottomPad)

        // Subtle center guide line.
        let centerX = insetX + plotWidth * 0.5
        var centerGuide = Path()
        centerGuide.move(to: CGPoint(x: centerX, y: topPad))
        centerGuide.addLine(to: CGPoint(x: centerX, y: size.height - bottomPad))
        context.stroke(
            centerGuide,
            with: .color(.white.opacity(0.2)),
            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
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

        context.fill(fillPath, with: .color(curveColor.opacity(parameters.bypass ? 0.14 : 0.24)))
        context.stroke(
            strokePath,
            with: .color(curveColor.opacity(parameters.bypass ? 0.65 : 0.95)),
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
            with: .color(curveColor.opacity(parameters.bypass ? 0.55 : 0.9)),
            lineWidth: 1.5
        )
    }

    private var activeCurveColor: Color {
        if parameters.bypass {
            return DesignTokens.Status.bypass
        }
        if !isRunning {
            return DesignTokens.Status.stopped
        }
        switch parameters.mode {
        case .isolate:
            return DesignTokens.Status.maskIsolate
        case .cut:
            return DesignTokens.Status.maskCut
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
