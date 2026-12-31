import AppKit
import Foundation
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
import SwiftUI

/// Pure geometry, mask-gain, and color-mapping helpers for the 2D pan-by-frequency map.
struct SpatialMapCoordinateMapper: Sendable, Equatable {
    private static let ln2: Double = 0.6931471805599453
    private static let silenceLevelThreshold: Float = 0.01

    let configuration: SpatialSpectrumGridConfiguration

    init(configuration: SpatialSpectrumGridConfiguration = SpatialSpectrumGridConfiguration()) {
        self.configuration = configuration.sanitized
    }

    func x(forPan pan: Float, in plotRect: CGRect) -> CGFloat {
        let normX = configuration.normalizedX(forPan: pan)
        return plotRect.minX + CGFloat(normX) * max(1.0, plotRect.width)
    }

    func y(forFrequencyHz frequencyHz: Float, in plotRect: CGRect) -> CGFloat {
        let normY = configuration.normalizedY(forFrequencyHz: frequencyHz)
        return plotRect.maxY - CGFloat(normY) * max(1.0, plotRect.height)
    }

    func point(pan: Float, frequencyHz: Float, in plotRect: CGRect) -> CGPoint {
        CGPoint(x: x(forPan: pan, in: plotRect), y: y(forFrequencyHz: frequencyHz, in: plotRect))
    }

    func pan(forX x: CGFloat, in plotRect: CGRect) -> Float {
        guard x.isFinite, plotRect.width > 0.0 else {
            return 0.0
        }
        let normX = Double((x - plotRect.minX) / plotRect.width)
        return configuration.pan(forNormalizedX: normX)
    }

    func frequencyHz(forY y: CGFloat, in plotRect: CGRect) -> Float {
        guard y.isFinite, plotRect.height > 0.0 else {
            return configuration.minFrequencyHz
        }
        let normY = Double((plotRect.maxY - y) / plotRect.height)
        return configuration.frequencyHz(forNormalizedY: normY)
    }

    /// Computes the 2D bounding rectangle of the active spatial + frequency target region.
    func targetBandRect(for parameters: SpatialParameters, in plotRect: CGRect) -> CGRect {
        let leftPan = max(SpatialParameters.panRange.lowerBound, parameters.pan - parameters.width * 0.5)
        let rightPan = min(SpatialParameters.panRange.upperBound, parameters.pan + parameters.width * 0.5)
        let xLeft = x(forPan: leftPan, in: plotRect)
        let xRight = x(forPan: rightPan, in: plotRect)
        let rectX = min(xLeft, xRight)
        let rectWidth = max(0.0, abs(xRight - xLeft))

        let lowHz = parameters.hpfEnabled ? parameters.hpfFrequencyHz : configuration.minFrequencyHz
        let highHz = parameters.lpfEnabled ? parameters.lpfFrequencyHz : configuration.maxFrequencyHz

        if lowHz > highHz {
            let collapsedY = y(forFrequencyHz: lowHz, in: plotRect)
            return CGRect(x: rectX, y: collapsedY, width: rectWidth, height: 0.0)
        }

        let yTop = y(forFrequencyHz: highHz, in: plotRect)
        let yBottom = y(forFrequencyHz: lowHz, in: plotRect)
        return CGRect(
            x: rectX,
            y: min(yTop, yBottom),
            width: rectWidth,
            height: max(0.0, abs(yBottom - yTop))
        )
    }

    /// Evaluates the combined spatial + 24 dB/oct band-mask gain at `(pan, frequencyHz)`.
    func effectiveMaskGain(pan: Float, frequencyHz: Float, parameters: SpatialParameters) -> Double {
        if parameters.bypass {
            return 1.0
        }
        let halfWidth = max(
            Double(SpatialParameters.widthRange.lowerBound) * 0.5,
            Double(parameters.width) * 0.5
        )
        let distance = abs(Double(pan) - Double(parameters.pan))
        let spatialSoftMask = exp((-Self.ln2 / (halfWidth * halfWidth)) * distance * distance)
        let bandMask = Double(SpatialIsolationProcessor.bandMaskGain(at: frequencyHz, parameters: parameters))
        let combinedMask = spatialSoftMask * bandMask

        let attenuation: Double
        switch parameters.mode {
        case .isolate:
            attenuation = 1.0 - combinedMask
        case .cut:
            attenuation = combinedMask
        }
        return min(max(1.0 - Double(parameters.depth) * attenuation, 0.0), 1.0)
    }

    /// Maps a normalized `[0.0, 1.0]` energy level to RGBA heatmap components.
    func heatColorComponents(
        for normalizedLevel: Float
    ) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        guard normalizedLevel.isFinite, normalizedLevel > Self.silenceLevelThreshold else {
            return (red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        }

        let t = Double(min(max((normalizedLevel - Self.silenceLevelThreshold) / 0.99, 0.0), 1.0))
        let alpha = 0.35 + 0.65 * pow(t, 0.75)

        let stops: [(pos: Double, r: Double, g: Double, b: Double)] = [
            (0.00, 0.08, 0.24, 0.62),
            (0.35, 0.06, 0.72, 0.88),
            (0.72, 0.98, 0.68, 0.16),
            (1.00, 1.00, 0.96, 0.88),
        ]

        for index in 0..<(stops.count - 1) {
            let start = stops[index]
            let end = stops[index + 1]
            if t <= end.pos {
                let localT = (t - start.pos) / max(1e-6, end.pos - start.pos)
                return (
                    red: start.r + (end.r - start.r) * localT,
                    green: start.g + (end.g - start.g) * localT,
                    blue: start.b + (end.b - start.b) * localT,
                    alpha: alpha
                )
            }
        }

        let last = stops[stops.count - 1]
        return (red: last.r, green: last.g, blue: last.b, alpha: alpha)
    }
}

/// Real-time 2D stereo pan-by-logarithmic-frequency heatmap view with interactive mask overlay.
struct SpatialSpectrumMapView: View {
    let spectrumBuffer: SpatialSpectrumBuffer
    let renderCache: SpectrumRenderCache
    let parameters: SpatialParameters
    let operationalStatus: OperationalStatus
    let isRenderingActive: Bool
    let onPanChange: (Float) -> Void
    let onResetPan: () -> Void
    let onVisibilityAttachedChange: (Bool) -> Void
    var minPlotHeight: CGFloat = MainWindowLayoutMetrics.spectrumMapMinHeight
    var expandsVertically: Bool = false
    var inputMode: AudioInputMode = .liveCapture

    static func stoppedStatusMessage(for inputMode: AudioInputMode) -> String {
        switch inputMode {
        case .liveCapture:
            return PhaslitL10n.string("spectrum.map.stopped.live")
        case .filePlayback:
            return PhaslitL10n.string("spectrum.map.stopped.file")
        }
    }

    static func horizontalAxisLabels(for axis: SpatialSlitAxis) -> [String] {
        PhaslitFormatting.horizontalAxisTickLabels(for: axis)
    }

    static func interactionHelpText(for axis: SpatialSlitAxis) -> String {
        switch axis {
        case .space:
            return PhaslitL10n.string("spectrum.map.help.space")
        case .motion:
            return PhaslitL10n.string("spectrum.map.help.motion")
        }
    }

    private static let leftAxisWidth: CGFloat = 30
    private static let rightPadding: CGFloat = 8
    private static let topPadding: CGFloat = 8
    private static let bottomPadding: CGFloat = 8
    private static let frequencyTicks: [(hz: Float, label: String)] = [
        (20_000, "20k"),
        (5_000, "5k"),
        (1_000, "1k"),
        (200, "200"),
        (50, "50"),
        (20, "20"),
    ]
    private static let panTicks: [Float] = [-1.0, -0.5, 0.0, 0.5, 1.0]

    var body: some View {
        let mapper = SpatialMapCoordinateMapper(configuration: spectrumBuffer.configuration)

        VStack(spacing: 4) {
            GeometryReader { geometry in
                let plotRect = Self.plotRect(for: geometry.size)

                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isRenderingActive)) { timeline in
                    Canvas { context, size in
                        // Reference `timeline.date` inside the Canvas renderer so SwiftUI treats each
                        // timeline tick as a fresh draw input and re-invokes `pullLatest`.
                        let frameDate = timeline.date
                        if isRenderingActive {
                            renderCache.pullLatest(from: spectrumBuffer, at: frameDate)
                        }
                        let canvasPlotRect = Self.plotRect(for: size)
                        drawMap(
                            in: &context,
                            size: size,
                            plotRect: canvasPlotRect,
                            mapper: mapper
                        )
                    }
                }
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
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let newPan = mapper.pan(forX: value.location.x, in: plotRect)
                            onPanChange(newPan)
                        }
                )
                .onTapGesture(count: 2) {
                    onResetPan()
                }
            }
            .frame(
                minHeight: minPlotHeight,
                idealHeight: MainWindowLayoutMetrics.spectrumMapCompactHeight,
                maxHeight: expandsVertically ? .infinity : minPlotHeight
            )
            .reportMainWindowLayoutFrame("spectrumPlotArea")
            .help(Self.interactionHelpText(for: parameters.axis))

            HorizontalAxisTicksView(labels: Self.horizontalAxisLabels(for: parameters.axis))
                .padding(.leading, Self.leftAxisWidth)
                .padding(.trailing, Self.rightPadding)
        }
        .onAppear {
            onVisibilityAttachedChange(true)
        }
        .onDisappear {
            onVisibilityAttachedChange(false)
        }
        .onChange(of: operationalStatus == .stopped) { _, isStopped in
            if isStopped {
                renderCache.clear()
            }
        }
        .onChange(of: isRenderingActive) { _, active in
            if !active, operationalStatus == .stopped {
                renderCache.clear()
            }
        }
    }

    // MARK: - Canvas Drawing

    private static func plotRect(for size: CGSize) -> CGRect {
        let width = max(1.0, size.width - leftAxisWidth - rightPadding)
        let height = max(1.0, size.height - topPadding - bottomPadding)
        return CGRect(x: leftAxisWidth, y: topPadding, width: width, height: height)
    }

    private func drawMap(
        in context: inout GraphicsContext,
        size: CGSize,
        plotRect: CGRect,
        mapper: SpatialMapCoordinateMapper
    ) {
        drawGridAndAxes(in: &context, plotRect: plotRect, mapper: mapper)

        let snapshot = renderCache.snapshot
        if operationalStatus != .stopped {
            drawHeatmap(in: &context, plotRect: plotRect, snapshot: snapshot, mapper: mapper)
        }

        drawMaskOverlay(in: &context, plotRect: plotRect, mapper: mapper)
        drawStatusOverlay(in: &context, plotRect: plotRect, snapshot: snapshot)
    }

    private func drawGridAndAxes(
        in context: inout GraphicsContext,
        plotRect: CGRect,
        mapper: SpatialMapCoordinateMapper
    ) {
        context.stroke(
            Path(plotRect),
            with: .color(.white.opacity(0.14)),
            lineWidth: 1.0
        )

        for tick in Self.frequencyTicks {
            let yPos = mapper.y(forFrequencyHz: tick.hz, in: plotRect)
            var line = Path()
            line.move(to: CGPoint(x: plotRect.minX, y: yPos))
            line.addLine(to: CGPoint(x: plotRect.maxX, y: yPos))
            context.stroke(
                line,
                with: .color(.white.opacity(0.08)),
                style: StrokeStyle(lineWidth: 0.75, dash: [2, 3])
            )

            let label = Text(tick.label)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
            context.draw(
                label,
                at: CGPoint(x: Self.leftAxisWidth - 4, y: yPos),
                anchor: .trailing
            )
        }

        for panTick in Self.panTicks {
            let xPos = mapper.x(forPan: panTick, in: plotRect)
            var line = Path()
            line.move(to: CGPoint(x: xPos, y: plotRect.minY))
            line.addLine(to: CGPoint(x: xPos, y: plotRect.maxY))
            let isCenter = abs(panTick) < 1e-4
            context.stroke(
                line,
                with: .color(.white.opacity(isCenter ? 0.2 : 0.08)),
                style: StrokeStyle(lineWidth: isCenter ? 1.0 : 0.75, dash: isCenter ? [3, 3] : [2, 4])
            )
        }
    }

    private func drawHeatmap(
        in context: inout GraphicsContext,
        plotRect: CGRect,
        snapshot: SpatialSpectrumSnapshot,
        mapper: SpatialMapCoordinateMapper
    ) {
        let config = snapshot.configuration
        let cols = config.panColumns
        let bands = config.frequencyBands
        guard cols > 1, bands > 1 else {
            return
        }

        let colStep = plotRect.width / CGFloat(cols - 1)
        let cellWidth = colStep + 0.6

        context.drawLayer { layer in
            layer.clip(to: Path(plotRect))

            for band in 0..<bands {
                let bounds = config.bandFrequencyBounds(for: band)
                let yTop = mapper.y(forFrequencyHz: bounds.highHz, in: plotRect)
                let yBottom = mapper.y(forFrequencyHz: bounds.lowHz, in: plotRect)
                let cellHeight = max(1.0, yBottom - yTop) + 0.6

                for col in 0..<cols {
                    let level = snapshot.value(panIndex: col, bandIndex: band)
                    let color = mapper.heatColorComponents(for: level)
                    guard color.alpha > 0.0 else {
                        continue
                    }

                    let centerX = mapper.x(forPan: config.pan(forColumn: col), in: plotRect)
                    let rect = CGRect(
                        x: centerX - cellWidth * 0.5,
                        y: yTop,
                        width: cellWidth,
                        height: cellHeight
                    )
                    layer.fill(
                        Path(rect),
                        with: .color(
                            Color(red: color.red, green: color.green, blue: color.blue).opacity(color.alpha)
                        )
                    )
                }
            }
        }
    }

    private func drawMaskOverlay(
        in context: inout GraphicsContext,
        plotRect: CGRect,
        mapper: SpatialMapCoordinateMapper
    ) {
        let targetRect = mapper.targetBandRect(for: parameters, in: plotRect)
        let activeColor = overlayColor
        let depth = Double(parameters.depth)
        let isStopped = operationalStatus == .stopped

        if parameters.bypass {
            if !targetRect.isEmpty {
                context.stroke(
                    Path(targetRect),
                    with: .color(DesignTokens.Status.bypass.opacity(0.75)),
                    style: StrokeStyle(lineWidth: 1.25, dash: [4, 3])
                )
            }
        } else {
            switch parameters.mode {
            case .isolate:
                var outsidePath = Path()
                outsidePath.addRect(plotRect)
                if !targetRect.isEmpty {
                    outsidePath.addRect(targetRect)
                }
                let shadeAlpha = isStopped ? 0.14 : (0.16 + 0.42 * depth)
                context.fill(
                    outsidePath,
                    with: .color(.black.opacity(shadeAlpha)),
                    style: FillStyle(eoFill: true)
                )
                if !targetRect.isEmpty {
                    context.stroke(
                        Path(targetRect),
                        with: .color(activeColor.opacity(isStopped ? 0.45 : 0.85)),
                        lineWidth: 1.25
                    )
                }

            case .cut:
                if !targetRect.isEmpty {
                    let cutAlpha = isStopped ? 0.10 : (0.14 + 0.30 * depth)
                    context.fill(
                        Path(targetRect),
                        with: .color(DesignTokens.Status.maskCut.opacity(cutAlpha))
                    )
                    context.stroke(
                        Path(targetRect),
                        with: .color(DesignTokens.Status.maskCut.opacity(isStopped ? 0.45 : 0.85)),
                        lineWidth: 1.25
                    )
                }
            }
        }

        // Target pan center line.
        let panX = mapper.x(forPan: parameters.pan, in: plotRect)
        var panLine = Path()
        panLine.move(to: CGPoint(x: panX, y: plotRect.minY))
        panLine.addLine(to: CGPoint(x: panX, y: plotRect.maxY))
        context.stroke(
            panLine,
            with: .color(activeColor.opacity(parameters.bypass ? 0.5 : (isStopped ? 0.55 : 0.92))),
            style: StrokeStyle(lineWidth: 1.5, dash: parameters.bypass ? [4, 3] : [])
        )

        if parameters.hpfEnabled {
            drawCutoffLine(
                in: &context,
                plotRect: plotRect,
                yPos: mapper.y(forFrequencyHz: parameters.hpfFrequencyHz, in: plotRect),
                label: "HPF",
                color: activeColor,
                isDashed: parameters.bypass,
                labelBelow: false
            )
        }
        if parameters.lpfEnabled {
            drawCutoffLine(
                in: &context,
                plotRect: plotRect,
                yPos: mapper.y(forFrequencyHz: parameters.lpfFrequencyHz, in: plotRect),
                label: "LPF",
                color: activeColor,
                isDashed: parameters.bypass,
                labelBelow: true
            )
        }
    }

    private func drawCutoffLine(
        in context: inout GraphicsContext,
        plotRect: CGRect,
        yPos: CGFloat,
        label: String,
        color: Color,
        isDashed: Bool,
        labelBelow: Bool
    ) {
        var line = Path()
        line.move(to: CGPoint(x: plotRect.minX, y: yPos))
        line.addLine(to: CGPoint(x: plotRect.maxX, y: yPos))
        context.stroke(
            line,
            with: .color(color.opacity(isDashed ? 0.45 : 0.8)),
            style: StrokeStyle(lineWidth: 1.1, dash: isDashed ? [4, 3] : [5, 3])
        )

        let text = Text(label)
            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(isDashed ? Color.white.opacity(0.82) : color.opacity(0.95))
        let offsetY: CGFloat = labelBelow ? 7 : -7
        let clampedY = min(max(yPos + offsetY, plotRect.minY + 7), plotRect.maxY - 7)
        context.draw(text, at: CGPoint(x: plotRect.minX + 4, y: clampedY), anchor: .leading)
    }

    private func drawStatusOverlay(
        in context: inout GraphicsContext,
        plotRect: CGRect,
        snapshot: SpatialSpectrumSnapshot
    ) {
        let message: String?
        switch operationalStatus {
        case .stopped:
            message = Self.stoppedStatusMessage(for: inputMode)
        case .reconfiguring:
            message = PhaslitL10n.string("status.reconfiguring")
        case .paused:
            message = PhaslitL10n.string("status.paused")
        case .active, .bypassed:
            message = snapshot.isSilent ? PhaslitL10n.string("spectrum.map.silent") : nil
        }

        guard let message else {
            return
        }

        let text = Text(message)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.65))
        context.draw(
            text,
            at: CGPoint(x: plotRect.midX, y: plotRect.midY),
            anchor: .center
        )
    }

    private var overlayColor: Color {
        if parameters.bypass {
            return DesignTokens.Status.bypass
        }
        switch parameters.mode {
        case .isolate:
            return DesignTokens.Status.maskIsolate
        case .cut:
            return DesignTokens.Status.maskCut
        }
    }
}

/// Observes the hosting `NSWindow` occlusion, miniaturization, close, and app-hide state so
/// offscreen 2D rendering pauses automatically and residency lifecycle stays synchronized.
struct WindowVisibilityObserver: NSViewRepresentable {
    let onVisibilityChange: @MainActor (Bool) -> Void
    var onWindowAttached: (@MainActor (NSWindow) -> Void)?
    var onWindowWillClose: (@MainActor (NSWindow) -> Void)?

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onVisibilityChange = onVisibilityChange
        view.onWindowAttached = onWindowAttached
        view.onWindowWillClose = onWindowWillClose
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
        nsView.onWindowAttached = onWindowAttached
        nsView.onWindowWillClose = onWindowWillClose
        if let window = nsView.window, window.isVisible {
            onWindowAttached?(window)
        }
        nsView.evaluateVisibility()
    }

    static func dismantleNSView(_ nsView: ObserverNSView, coordinator: ()) {
        nsView.cleanupObservers()
        nsView.reportVisibility(false)
    }

    final class ObserverNSView: NSView {
        var onVisibilityChange: (@MainActor (Bool) -> Void)?
        var onWindowAttached: (@MainActor (NSWindow) -> Void)?
        var onWindowWillClose: (@MainActor (NSWindow) -> Void)?
        private nonisolated(unsafe) var tokens: [any NSObjectProtocol] = []
        private var lastReportedVisibility: Bool?

        deinit {
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            cleanupObservers()

            guard let window else {
                reportVisibility(false)
                return
            }

            onWindowAttached?(window)

            let center = NotificationCenter.default
            let windowNames: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in windowNames {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.evaluateVisibility()
                    }
                }
                tokens.append(token)
            }

            let miniToken = center.addObserver(
                forName: NSWindow.willMiniaturizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reportVisibility(false)
                }
            }
            tokens.append(miniToken)

            let closeToken = center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    let visibilityCallback = self?.onVisibilityChange
                    let closeCallback = self?.onWindowWillClose
                    let closingWindow = window
                    self?.markReportedVisibility(false)
                    Task { @MainActor in
                        visibilityCallback?(false)
                        if let closingWindow {
                            closeCallback?(closingWindow)
                        }
                    }
                }
            }
            tokens.append(closeToken)

            let appNames: [Notification.Name] = [
                NSApplication.didHideNotification,
                NSApplication.didUnhideNotification,
            ]
            for name in appNames {
                let token = center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.evaluateVisibility()
                    }
                }
                tokens.append(token)
            }

            evaluateVisibility()
        }

        func evaluateVisibility() {
            guard let window else {
                reportVisibility(false)
                return
            }
            let isVisible =
                window.occlusionState.contains(.visible)
                && !window.isMiniaturized
                && !NSApp.isHidden
            reportVisibility(isVisible)
        }

        func cleanupObservers() {
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
            }
            tokens.removeAll()
        }

        func markReportedVisibility(_ visible: Bool) {
            lastReportedVisibility = visible
        }

        func reportVisibility(_ visible: Bool) {
            guard lastReportedVisibility != visible else {
                return
            }
            lastReportedVisibility = visible
            let callback = onVisibilityChange
            Task { @MainActor in
                callback?(visible)
            }
        }
    }
}
