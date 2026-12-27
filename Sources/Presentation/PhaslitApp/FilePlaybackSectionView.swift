import Observation
import PhaslitApplication
import PhaslitDSP
import SwiftUI
import UniformTypeIdentifiers

/// Pure coordinate conversion helpers for `PlaybackSeekBarView` and its A-B loop overlay.
enum PlaybackSeekBarGeometry {
    struct Segment: Equatable, Sendable {
        let x: Double
        let width: Double
    }

    static func fraction(for time: TimeInterval, duration: TimeInterval) -> Double {
        guard time.isFinite, duration.isFinite, duration > 0 else {
            return 0
        }
        return min(max(time / duration, 0), 1)
    }

    static func time(forX x: Double, width: Double, duration: TimeInterval) -> TimeInterval {
        guard x.isFinite, width.isFinite, duration.isFinite, width > 0, duration > 0 else {
            return 0
        }
        let ratio = min(max(x / width, 0), 1)
        return ratio * duration
    }

    static func xPosition(for time: TimeInterval, width: Double, duration: TimeInterval) -> Double {
        guard width.isFinite, width > 0 else {
            return 0
        }
        return fraction(for: time, duration: duration) * width
    }

    static func loopSegment(
        pointA: TimeInterval?,
        pointB: TimeInterval?,
        width: Double,
        duration: TimeInterval
    ) -> Segment? {
        guard let pointA, let pointB, pointA.isFinite, pointB.isFinite,
            width.isFinite, width > 0, duration.isFinite, duration > 0,
            pointA < pointB
        else {
            return nil
        }
        let startX = xPosition(for: pointA, width: width, duration: duration)
        let endX = xPosition(for: pointB, width: width, duration: duration)
        guard endX > startX else {
            return nil
        }
        return Segment(x: startX, width: max(endX - startX, 2))
    }
}

/// File playback transport dock: loaded file info, file picker, A-B visualized seek bar with
/// return-to-start button, and equal-height sub-tabs (`速度・キー` / `A-B ループ`).
struct FilePlaybackSectionView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: FilePlaybackUIState

    init(viewModel: PhaslitViewModel) {
        self.viewModel = viewModel
        self.uiState = viewModel.filePlaybackUIState
    }

    var body: some View {
        SurfaceCard(
            horizontalPadding: DesignTokens.Spacing.md,
            verticalPadding: DesignTokens.Spacing.sm
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    fileInfo
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    Button {
                        uiState.isImporterPresented = true
                    } label: {
                        Label("ファイルを選択…", systemImage: "folder")
                            .font(DesignTokens.Typography.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(height: 30)

                seekRow

                Picker("ファイル操作タブ", selection: $uiState.selectedTab) {
                    ForEach(FilePlaybackDockTab.allCases, id: \.self) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)

                Group {
                    switch uiState.selectedTab {
                    case .speedAndKey:
                        speedAndTransposeTabContent
                    case .abLoop:
                        loopControlSection
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(height: DesignTokens.Layout.sourceDockHeight)
        .fileImporter(
            isPresented: $uiState.isImporterPresented,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadAudioFile(at: url)
            }
        }
    }

    // MARK: - File Info

    @ViewBuilder
    private var fileInfo: some View {
        if let fileName = viewModel.loadedFileName, let summary = viewModel.loadedFileSummary {
            VStack(alignment: .leading, spacing: 1) {
                Label(fileName, systemImage: "music.note")
                    .font(DesignTokens.Typography.parameterLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(summary)
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text("音声ファイルをドロップ、または選択")
                    .font(DesignTokens.Typography.parameterLabel)
                    .lineLimit(1)
                Text("WAV / MP3 / M4A / AIFF / FLAC 等")
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Seek Bar & Return to Start

    private var seekRow: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Button {
                viewModel.returnToStart()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(DesignTokens.Typography.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!viewModel.hasLoadedAudioFile)
            .help("先頭へ戻る（A-B ループ有効時は A 点へ移動）")
            .accessibilityLabel("先頭へ戻る")

            Text(PhaslitViewModel.formatPlaybackTime(viewModel.playbackCurrentTime))
                .font(DesignTokens.Typography.numericCaption)
                .foregroundStyle(.secondary)
                .frame(minWidth: DesignTokens.Typography.NumericMinWidth.time, alignment: .trailing)

            PlaybackSeekBarView(
                currentTime: viewModel.playbackCurrentTime,
                duration: viewModel.playbackDuration,
                pointA: viewModel.loopPointA,
                pointB: viewModel.loopPointB,
                isLoopEnabled: viewModel.isLoopEnabled,
                isEnabled: viewModel.hasLoadedAudioFile,
                isSeeking: viewModel.isSeeking,
                onBeginSeeking: { viewModel.beginSeeking() },
                onUpdateSeeking: { viewModel.updateSeekingPreview($0) },
                onEndSeeking: { viewModel.endSeeking(at: $0) },
                onStepSeek: { viewModel.seekFile(to: $0) }
            )

            Text(PhaslitViewModel.formatPlaybackTime(viewModel.playbackDuration))
                .font(DesignTokens.Typography.numericCaption)
                .foregroundStyle(.secondary)
                .frame(minWidth: DesignTokens.Typography.NumericMinWidth.time, alignment: .leading)
        }
    }

    // MARK: - Sub-Tab 1: Speed & Transpose

    private var speedAndTransposeTabContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            speedControlSection

            Divider()

            TransposeControlView(
                transpose: viewModel.filePitchTranspose,
                isTransposeEnabled: viewModel.isFilePitchTransposeEnabled,
                onToggleEnabled: { viewModel.setFilePitchTransposeEnabled($0) },
                onChange: { viewModel.setFilePitchTranspose($0) },
                onStep: { viewModel.stepFilePitchTranspose(by: $0) },
                onReset: { viewModel.resetFilePitchTranspose() }
            )
        }
    }

    private var speedControlSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Label("再生速度", systemImage: "gauge.with.needle")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: DesignTokens.Spacing.xxs)
                Button {
                    viewModel.stepPlaybackRate(by: -PhaslitViewModel.playbackSpeedStep)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.playbackRate <= PhaslitViewModel.playbackSpeedMinRate + 1e-4)
                .keyboardShortcut("-", modifiers: .command)
                .help("再生速度を 0.05x 下げる（⌘-）")

                Text(viewModel.formattedPlaybackRate)
                    .font(DesignTokens.Typography.numericCaption.weight(.medium))
                    .frame(minWidth: DesignTokens.Typography.NumericMinWidth.speed, alignment: .center)

                Button {
                    viewModel.stepPlaybackRate(by: PhaslitViewModel.playbackSpeedStep)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.playbackRate >= PhaslitViewModel.playbackSpeedMaxRate - 1e-4)
                .keyboardShortcut("=", modifiers: .command)
                .help("再生速度を 0.05x 上げる（⌘=）")

                Button("1.0x") {
                    viewModel.resetPlaybackRate()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isPlaybackRateDefault)
                .keyboardShortcut("0", modifiers: .command)
                .help("再生速度を 1.00x にリセット（⌘0）")
            }

            HStack(spacing: DesignTokens.Spacing.xs) {
                Slider(
                    value: $viewModel.playbackRate,
                    in: PhaslitViewModel.playbackSpeedRange,
                    step: PhaslitViewModel.playbackSpeedStep
                )
                .controlSize(.small)

                HStack(spacing: 3) {
                    ForEach(PhaslitViewModel.playbackSpeedPresets, id: \.self) { preset in
                        speedPresetButton(preset)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func speedPresetButton(_ preset: Float) -> some View {
        let isSelected = abs(viewModel.playbackRate - preset) < 0.005
        let label = Self.formatPresetRate(preset)
        if isSelected {
            Button(label) {
                viewModel.setPlaybackRate(preset)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        } else {
            Button(label) {
                viewModel.setPlaybackRate(preset)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }

    private static func formatPresetRate(_ rate: Float) -> String {
        if abs((rate * 10).rounded() - rate * 10) < 1e-3 {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%.2fx", rate)
    }

    // MARK: - Sub-Tab 2: A-B Loop Controls

    private var loopControlSection: some View {
        let hasFile = viewModel.hasLoadedAudioFile

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Label("A-B ループ", systemImage: "repeat")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: DesignTokens.Spacing.xxs)
                loopToggleButton
                Button("クリア") {
                    viewModel.clearLoopPoints()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!viewModel.hasAnyLoopPoint)
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .help("A-B 点をクリア（⇧⌘L）")
            }

            loopEndpointRow(
                title: "A を設定",
                point: viewModel.loopPointA,
                shortcutKey: "[",
                shortcutHelp: "現在の再生位置を A 点に設定（⌘[）",
                hasFile: hasFile,
                onSet: { viewModel.setLoopPointA() },
                onJump: { viewModel.jumpToLoopPointA() },
                onNudge: { viewModel.nudgeLoopPointA(by: $0) }
            )

            loopEndpointRow(
                title: "B を設定",
                point: viewModel.loopPointB,
                shortcutKey: "]",
                shortcutHelp: "現在の再生位置を B 点に設定（⌘]）",
                hasFile: hasFile,
                onSet: { viewModel.setLoopPointB() },
                onJump: nil,
                onNudge: { viewModel.nudgeLoopPointB(by: $0) }
            )
        }
    }

    @ViewBuilder
    private var loopToggleButton: some View {
        if viewModel.isLoopEnabled {
            Button {
                viewModel.toggleLoopEnabled()
            } label: {
                Label("ループ ON", systemImage: "repeat")
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Status.warning)
            .controlSize(.mini)
            .disabled(!viewModel.canToggleLoop)
            .keyboardShortcut("l", modifiers: .command)
            .help("A-B ループをオフにする（⌘L）")
        } else {
            Button {
                viewModel.toggleLoopEnabled()
            } label: {
                Label("ループ OFF", systemImage: "repeat")
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!viewModel.canToggleLoop)
            .keyboardShortcut("l", modifiers: .command)
            .help("A-B ループをオンにする（⌘L）")
        }
    }

    private func loopEndpointRow(
        title: String,
        point: TimeInterval?,
        shortcutKey: KeyEquivalent,
        shortcutHelp: String,
        hasFile: Bool,
        onSet: @escaping () -> Void,
        onJump: (() -> Void)?,
        onNudge: @escaping (TimeInterval) -> Void
    ) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Button(title, action: onSet)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!hasFile)
                .keyboardShortcut(shortcutKey, modifiers: .command)
                .help(shortcutHelp)

            if let point {
                if let onJump {
                    Button {
                        onJump()
                    } label: {
                        Text(PhaslitViewModel.formatPrecisePlaybackTime(point))
                            .font(DesignTokens.Typography.numericCaption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .help("クリックして A 点へ移動")
                } else {
                    Text(PhaslitViewModel.formatPrecisePlaybackTime(point))
                        .font(DesignTokens.Typography.numericCaption)
                        .foregroundStyle(.primary)
                }
            } else {
                Text("--:--.-")
                    .font(DesignTokens.Typography.numericCaption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: DesignTokens.Spacing.xxs)

            Button("−0.1s") {
                onNudge(-PhaslitViewModel.loopNudgeStep)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!hasFile || point == nil)
            .help("0.1 秒前に微調整")

            Button("+0.1s") {
                onNudge(PhaslitViewModel.loopNudgeStep)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!hasFile || point == nil)
            .help("0.1 秒後に微調整")
        }
    }
}

/// Interactive playback seek bar with A-B loop range highlight and A/B endpoint markers.
private struct PlaybackSeekBarView: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    let pointA: TimeInterval?
    let pointB: TimeInterval?
    let isLoopEnabled: Bool
    let isEnabled: Bool
    let isSeeking: Bool
    let onBeginSeeking: () -> Void
    let onUpdateSeeking: (TimeInterval) -> Void
    let onEndSeeking: (TimeInterval) -> Void
    let onStepSeek: (TimeInterval) -> Void

    private static let thumbRadius: Double = 6
    private static let trackHeight: CGFloat = 5
    private static let barHeight: CGFloat = 22

    var body: some View {
        GeometryReader { proxy in
            let fullWidth = max(Double(proxy.size.width), 1)
            let inset = Self.thumbRadius
            let trackWidth = max(fullWidth - inset * 2, 1)
            let progressX = PlaybackSeekBarGeometry.xPosition(
                for: currentTime,
                width: trackWidth,
                duration: duration
            )
            let loopSegment = PlaybackSeekBarGeometry.loopSegment(
                pointA: pointA,
                pointB: pointB,
                width: trackWidth,
                duration: duration
            )
            let loopTint: Color = isLoopEnabled ? DesignTokens.Status.warning : .secondary

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(width: trackWidth, height: Self.trackHeight)
                    .offset(x: inset)

                Capsule()
                    .fill(Color.accentColor.opacity(isEnabled ? 0.65 : 0.25))
                    .frame(width: max(progressX, 0), height: Self.trackHeight)
                    .offset(x: inset)

                if let loopSegment {
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(loopTint.opacity(isLoopEnabled ? 0.45 : 0.25))
                        .overlay {
                            RoundedRectangle(cornerRadius: 2.5)
                                .strokeBorder(loopTint.opacity(isLoopEnabled ? 0.9 : 0.55), lineWidth: 1)
                        }
                        .frame(width: loopSegment.width, height: Self.trackHeight + 3)
                        .offset(x: inset + loopSegment.x)
                }

                if let pointA {
                    let markerX = PlaybackSeekBarGeometry.xPosition(
                        for: pointA,
                        width: trackWidth,
                        duration: duration
                    )
                    endpointMarker(label: "A", color: loopTint)
                        .offset(x: inset + markerX - 1)
                }

                if let pointB {
                    let markerX = PlaybackSeekBarGeometry.xPosition(
                        for: pointB,
                        width: trackWidth,
                        duration: duration
                    )
                    endpointMarker(label: "B", color: loopTint)
                        .offset(x: inset + markerX - 1)
                }

                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay {
                        Circle()
                            .strokeBorder(Color.primary.opacity(isEnabled ? 0.35 : 0.15), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: Self.thumbRadius * 2, height: Self.thumbRadius * 2)
                    .offset(x: progressX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else {
                            return
                        }
                        if !isSeeking {
                            onBeginSeeking()
                        }
                        let localX = Double(value.location.x) - inset
                        let target = PlaybackSeekBarGeometry.time(
                            forX: localX,
                            width: trackWidth,
                            duration: duration
                        )
                        onUpdateSeeking(target)
                    }
                    .onEnded { value in
                        guard isEnabled else {
                            return
                        }
                        let localX = Double(value.location.x) - inset
                        let target = PlaybackSeekBarGeometry.time(
                            forX: localX,
                            width: trackWidth,
                            duration: duration
                        )
                        onEndSeeking(target)
                    }
            )
        }
        .frame(height: Self.barHeight)
        .opacity(isEnabled ? 1.0 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("再生位置")
        .accessibilityValue(PhaslitViewModel.formatPlaybackTime(currentTime))
        .accessibilityAdjustableAction { direction in
            guard isEnabled, duration > 0 else {
                return
            }
            let step = max(duration * 0.05, 1.0)
            switch direction {
            case .increment:
                onStepSeek(min(currentTime + step, duration))
            case .decrement:
                onStepSeek(max(currentTime - step, 0))
            @unknown default:
                break
            }
        }
    }

    private func endpointMarker(label: String, color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(width: 2, height: Self.trackHeight + 5)
            .overlay(alignment: .top) {
                Text(label)
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .frame(width: 12, height: 9)
                    .offset(y: -9.5)
            }
            .allowsHitTesting(false)
    }
}
