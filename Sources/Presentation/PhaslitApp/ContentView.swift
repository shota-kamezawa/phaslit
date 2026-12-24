import AppKit
import PhaslitApplication
import PhaslitDSP
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var viewModel: PhaslitViewModel
    var onRegisterMainWindowOpener: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    var onMainWindowAttached: (@MainActor (NSWindow) -> Void)?
    var onMainWindowClosed: (@MainActor (NSWindow) -> Void)?

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, MainWindowLayoutMetrics.contentHorizontalPadding)
                .padding(.vertical, 10)
            Divider()
            mainContentArea
            Divider()
            footerActionSection
                .padding(.horizontal, MainWindowLayoutMetrics.contentHorizontalPadding)
                .padding(.vertical, 10)
        }
        .frame(
            minWidth: MainWindowLayoutMetrics.minWidth,
            minHeight: MainWindowLayoutMetrics.minHeight
        )
        .onDrop(of: [.fileURL], isTargeted: fileDropTargetedBinding) { providers in
            handleFileDrop(providers)
        }
        .background(
            WindowVisibilityObserver(
                onVisibilityChange: { visible in
                    viewModel.setWindowVisible(visible)
                },
                onWindowAttached: { window in
                    onMainWindowAttached?(window)
                },
                onWindowWillClose: { window in
                    onMainWindowClosed?(window)
                }
            )
            .frame(width: 0, height: 0)
        )
        .onAppear {
            viewModel.startObservingProcesses()
            onRegisterMainWindowOpener? {
                openWindow(id: PhaslitApp.mainWindowID)
            }
        }
    }

    // MARK: - Header & Status

    private var headerSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                headerBrand
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                inputModePicker
                    .frame(width: 210)
                Spacer(minLength: 12)
                statusBadge
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    headerBrand
                    Spacer()
                    statusBadge
                }
                inputModePicker
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var headerBrand: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Phaslit")
                .font(.title3.weight(.semibold))
            Text("ステレオ定位 抽出 / 除去")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            if viewModel.operationalStatus == .reconfiguring {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 8, height: 8)
            }
            Text(viewModel.operationalStatus.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(viewModel.operationalStatus == .stopped ? .secondary : .primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(statusBadgeBackground, in: Capsule())
    }

    private var statusIndicatorColor: Color {
        switch viewModel.operationalStatus {
        case .stopped:
            return .secondary.opacity(0.45)
        case .active:
            return .green
        case .bypassed:
            return .orange
        case .reconfiguring:
            return .blue
        case .paused:
            return .yellow
        }
    }

    private var statusBadgeBackground: Color {
        switch viewModel.operationalStatus {
        case .stopped:
            return .secondary.opacity(0.14)
        case .active:
            return .green.opacity(0.16)
        case .bypassed:
            return .orange.opacity(0.18)
        case .reconfiguring:
            return .blue.opacity(0.16)
        case .paused:
            return .yellow.opacity(0.18)
        }
    }

    // MARK: - Main Responsive Content

    private var mainContentArea: some View {
        GeometryReader { viewport in
            let contentWidth = max(
                1,
                viewport.size.width - MainWindowLayoutMetrics.contentHorizontalPadding * 2
            )
            let isTwoColumn = MainWindowLayoutMetrics.isTwoColumn(contentWidth: contentWidth)
            let minTwoColumnHeight: CGFloat =
                hasTopBanner
                ? 0
                : max(0, viewport.size.height - MainWindowLayoutMetrics.contentVerticalPadding * 2)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    topBannersSection

                    AdaptiveTwoColumnLayout(
                        minTwoColumnHeight: minTwoColumnHeight
                    ) {
                        leadingColumn(isTwoColumn: isTwoColumn)
                        trailingColumn(isTwoColumn: isTwoColumn)
                    }
                }
                .padding(.horizontal, MainWindowLayoutMetrics.contentHorizontalPadding)
                .padding(.vertical, MainWindowLayoutMetrics.contentVerticalPadding)
                .frame(width: viewport.size.width, alignment: .topLeading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .overlay {
            if viewModel.inputMode == .liveCapture && viewModel.filePlaybackUIState.isDropTargeted {
                liveModeDropOverlay
            }
        }
    }

    private var hasTopBanner: Bool {
        viewModel.shouldShowPermissionGuidance
            || viewModel.statusNotice != nil
            || (!viewModel.shouldShowPermissionGuidance && viewModel.errorMessage != nil)
    }

    @ViewBuilder
    private var topBannersSection: some View {
        if viewModel.shouldShowPermissionGuidance {
            PermissionGuidanceView(
                detailMessage: viewModel.errorMessage,
                onOpenSettings: { viewModel.openAudioCaptureSettings() },
                onRetry: { viewModel.retryAfterPermissionGrant() }
            )
        }
        if let statusNotice = viewModel.statusNotice {
            noticeBanner(message: statusNotice)
        }
        if !viewModel.shouldShowPermissionGuidance, let errorMessage = viewModel.errorMessage {
            errorBanner(
                message: errorMessage,
                recoverySuggestion: viewModel.errorRecoverySuggestion
            )
        }
    }

    private func leadingColumn(isTwoColumn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch viewModel.inputMode {
            case .liveCapture:
                sourceSection
            case .filePlayback:
                FilePlaybackSectionView(viewModel: viewModel)
            }

            visualizationSection(expandsVertically: isTwoColumn)

            if isTwoColumn && viewModel.visualizationMode == .curve1D {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func trailingColumn(isTwoColumn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            presetSection
            spatialControlsSection
            frequencyFilterSection
            outputDeviceSection
            InputMonitorSectionView(monitor: viewModel.inputMonitor)
            residencySection
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: isTwoColumn ? .infinity : nil,
            alignment: .topLeading
        )
    }

    private var liveModeDropOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.accentColor.opacity(0.08))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                .padding(10)

            Label("ドロップして音声ファイルを読み込む", systemImage: "waveform.badge.plus")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
                }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Input Mode

    private var inputModePicker: some View {
        Picker("入力", selection: inputModeBinding) {
            Text("ライブ入力").tag(AudioInputMode.liveCapture)
            Text("ファイル再生").tag(AudioInputMode.filePlayback)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
    }

    private var inputModeBinding: Binding<AudioInputMode> {
        Binding(
            get: { viewModel.inputMode },
            set: { viewModel.selectInputMode($0) }
        )
    }

    private var fileDropTargetedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.filePlaybackUIState.isDropTargeted },
            set: { viewModel.filePlaybackUIState.isDropTargeted = $0 }
        )
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        Self.handleFileDrop(providers) { url in
            viewModel.loadAudioFile(at: url)
        }
    }

    internal static func handleFileDrop(
        _ providers: [NSItemProvider],
        onLoadURL: @escaping @MainActor (URL) -> Void
    ) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else {
                return
            }
            Task { @MainActor in
                onLoadURL(url)
            }
        }
        return true
    }

    // MARK: - Audio Source Selection

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("音声ソース")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    viewModel.refreshProcesses()
                } label: {
                    Label("一覧を更新", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            Picker("音声ソース", selection: sourceSelectionBinding) {
                Text(viewModel.systemAudioSourceOption.label)
                    .tag(viewModel.systemAudioSourceOption.id)

                if !viewModel.processSourceOptions.isEmpty || viewModel.orphanedSourceOption != nil {
                    Divider()
                }

                ForEach(viewModel.processSourceOptions) { option in
                    Text(option.label)
                        .tag(option.id)
                }

                if let orphaned = viewModel.orphanedSourceOption {
                    Text(orphaned.label)
                        .tag(orphaned.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)

            Divider()

            TransposeControlView(
                transpose: viewModel.livePitchTranspose,
                isTransposeEnabled: viewModel.isLivePitchTransposeEnabled,
                onToggleEnabled: { viewModel.setLivePitchTransposeEnabled($0) },
                onChange: { viewModel.setLivePitchTranspose($0) },
                onStep: { viewModel.stepLivePitchTranspose(by: $0) },
                onReset: { viewModel.resetLivePitchTranspose() }
            )

            if viewModel.isReconfiguring {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("出力デバイスの変更に合わせて再初期化しています…")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let sourceName = viewModel.activeSourceName,
                let outputDeviceName = viewModel.activeOutputDeviceName
            {
                HStack(spacing: 8) {
                    Label(sourceName, systemImage: "waveform")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Label(outputDeviceSummary(name: outputDeviceName), systemImage: "speaker.wave.2")
                        .lineLimit(1)
                    if let latencyPresentation = viewModel.latencyPresentation {
                        LatencyBadgeView(presentation: latencyPresentation, uiState: viewModel.latencyUIState)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("開始すると対象出力をミュートし、Phaslit 経由でリアルタイム処理して再生します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func outputDeviceSummary(name: String) -> String {
        if let sampleRateText = viewModel.activeOutputSampleRateText {
            return "\(name) (\(sampleRateText))"
        }
        return name
    }

    private var sourceSelectionBinding: Binding<String> {
        Binding(
            get: { viewModel.selectedSourceOptionID },
            set: { viewModel.selectSource(optionID: $0) }
        )
    }

    // MARK: - Visualization Section

    private func visualizationSection(expandsVertically: Bool) -> some View {
        let shouldExpandCard = expandsVertically && viewModel.visualizationMode == .map2D

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("スペクトル分布")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("表示切替", selection: $viewModel.visualizationMode) {
                    ForEach(SpatialVisualizationMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 150)
            }

            switch viewModel.visualizationMode {
            case .map2D:
                SpatialSpectrumMapView(
                    spectrumBuffer: viewModel.spectrumBuffer,
                    renderCache: viewModel.spectrumRenderCache,
                    parameters: viewModel.parameters,
                    operationalStatus: viewModel.operationalStatus,
                    isRenderingActive: viewModel.isSpectrumRenderingActive,
                    onPanChange: { viewModel.pan = $0 },
                    onResetPan: { viewModel.resetPan() },
                    onVisibilityAttachedChange: { viewModel.setVisualizationAttached($0) },
                    minPlotHeight: expandsVertically
                        ? MainWindowLayoutMetrics.spectrumMapMinHeight
                        : MainWindowLayoutMetrics.spectrumMapCompactHeight,
                    expandsVertically: expandsVertically
                )
            case .curve1D:
                SpatialFieldMeterView(
                    parameters: viewModel.parameters,
                    isRunning: viewModel.isRunning,
                    onResetPan: { viewModel.resetPan() }
                )
            }
        }
        .padding(10)
        .frame(
            maxWidth: .infinity,
            maxHeight: shouldExpandCard ? .infinity : nil,
            alignment: .topLeading
        )
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Preset Section

    private var presetSection: some View {
        PresetBarView(viewModel: viewModel)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Spatial DSP Controls

    private var spatialControlsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Mode")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Mode", selection: $viewModel.mode) {
                    Text("Isolate").tag(SpatialIsolationMode.isolate)
                    Text("Cut").tag(SpatialIsolationMode.cut)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 170)
            }

            panControlRow
            widthControlRow
            depthControlRow
            makeupGainControlRow

            Divider()

            Toggle(isOn: $viewModel.monoMonitor) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Mono Monitor")
                        .font(.subheadline.weight(.medium))
                    Text("処理後出力をモノラル合算して両耳からモニター")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            processingLatencyRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var processingLatencyRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("FFT サイズ")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Picker("FFT サイズ", selection: $viewModel.selectedFFTPreset) {
                ForEach(DSPFFTPreset.allCases, id: \.self) { preset in
                    Text(PhaslitViewModel.formatFFTPresetLabel(preset))
                        .tag(preset)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 204)
        }
        .help(viewModel.fftPresetHelpText)
    }

    private var panControlRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("Pan")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedPan)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .trailing)
                Button("中央") {
                    viewModel.resetPan()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isPanCentered)
                .help("Pan を中央（0.00）にリセット")
            }

            Slider(
                value: $viewModel.pan,
                in: SpatialParameters.panRange
            )
            .controlSize(.small)
        }
    }

    private var widthControlRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Width")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedWidth)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: $viewModel.width,
                in: SpatialParameters.widthRange
            )
            .controlSize(.small)
        }
    }

    private var depthControlRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Depth")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedDepth)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: $viewModel.depth,
                in: SpatialParameters.depthRange
            )
            .controlSize(.small)
        }
    }

    private var makeupGainControlRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("Gain")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(viewModel.formattedMakeupGain)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(viewModel.isMakeupGainDefault ? .secondary : .primary)
                    .frame(minWidth: 56, alignment: .trailing)
                Button("0 dB") {
                    viewModel.resetMakeupGain()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isMakeupGainDefault)
                .help("メイクアップゲインを 0 dB にリセット")
                .accessibilityLabel("メイクアップゲインを 0 dB にリセット")
            }

            Slider(
                value: $viewModel.makeupGainDb,
                in: SpatialParameters.makeupGainRange
            )
            .controlSize(.small)
            .accessibilityLabel("メイクアップゲイン")
            .accessibilityValue(viewModel.formattedMakeupGain)
        }
        .help("抽出・フィルタ後の Wet 出力音量を補償（0〜+12 dB・クリップ保護付き・Bypass 時は 0 dB）")
    }

    // MARK: - Frequency Band Filter Controls (HPF / LPF)

    private var frequencyFilterSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    viewModel.isFrequencyFilterExpanded.toggle()
                } label: {
                    HStack(alignment: .center, spacing: 6) {
                        Image(systemName: viewModel.isFrequencyFilterExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text("周波数帯域フィルタ")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        if viewModel.isFrequencyFilterExpanded {
                            Text("24 dB/oct")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    viewModel.isFrequencyFilterExpanded
                        ? "定位マスクの適用帯域を制限（24 dB/oct）・クリックで折りたたむ"
                        : "周波数帯域フィルタを展開"
                )

                Spacer(minLength: 4)

                if !viewModel.isFrequencyFilterExpanded {
                    Text(viewModel.frequencyFilterSummary)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(viewModel.isFrequencyFilterActive ? Color.accentColor : .secondary)
                        .lineLimit(1)
                }

                if viewModel.isFrequencyFilterExpanded || !viewModel.isFilterDefault {
                    Button("リセット") {
                        viewModel.resetFilters()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(viewModel.isFilterDefault)
                    .help("HPF / LPF を初期状態にリセット")
                }
            }

            if viewModel.isFrequencyFilterExpanded {
                frequencyControlRow(
                    title: "HPF",
                    isEnabled: $viewModel.hpfEnabled,
                    sliderValue: $viewModel.hpfSliderValue,
                    formattedFrequency: viewModel.formattedHPFFrequency,
                    helpText: "指定周波数より低い帯域を 24 dB/oct で減衰"
                )

                frequencyControlRow(
                    title: "LPF",
                    isEnabled: $viewModel.lpfEnabled,
                    sliderValue: $viewModel.lpfSliderValue,
                    formattedFrequency: viewModel.formattedLPFFrequency,
                    helpText: "指定周波数より高い帯域を 24 dB/oct で減衰"
                )

                HStack {
                    Text("20 Hz")
                    Spacer()
                    Text("200 Hz")
                    Spacer()
                    Text("2 kHz")
                    Spacer()
                    Text("20 kHz")
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func frequencyControlRow(
        title: String,
        isEnabled: Binding<Bool>,
        sliderValue: Binding<Double>,
        formattedFrequency: String,
        helpText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Toggle(title, isOn: isEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.subheadline.weight(.medium))
                    .help(helpText)
                Spacer()
                Text(formattedFrequency)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isEnabled.wrappedValue ? .primary : .secondary)
                    .frame(minWidth: 64, alignment: .trailing)
            }

            Slider(value: sliderValue, in: 0.0...1.0)
                .controlSize(.small)
                .opacity(isEnabled.wrappedValue ? 1.0 : 0.55)
        }
    }

    // MARK: - Shared Output Device Selection

    private var outputDeviceSection: some View {
        HStack(alignment: .center, spacing: 6) {
            Label("出力先", systemImage: "speaker.wave.2")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)

            Picker("出力デバイス", selection: outputDeviceSelectionBinding) {
                Text(viewModel.systemDefaultOutputDeviceOption.label)
                    .tag(viewModel.systemDefaultOutputDeviceOption.id)

                if !viewModel.outputDeviceOptions.isEmpty || viewModel.orphanedOutputDeviceOption != nil {
                    Divider()
                }

                ForEach(viewModel.outputDeviceOptions) { option in
                    Text(option.label)
                        .tag(option.id)
                }

                if let orphaned = viewModel.orphanedOutputDeviceOption {
                    Text(orphaned.label)
                        .tag(orphaned.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(maxWidth: .infinity)

            Button {
                viewModel.refreshOutputDevices()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("出力オーディオデバイス一覧を更新")
            .accessibilityLabel("出力オーディオデバイス一覧を更新")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var outputDeviceSelectionBinding: Binding<String> {
        Binding(
            get: { viewModel.selectedOutputDeviceOptionID },
            set: { viewModel.selectOutputDevice(optionID: $0) }
        )
    }

    // MARK: - Menu Bar Residency Controls

    private var residencySection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                residencyMenuBarToggle
                Spacer(minLength: 4)
                residencyHideDockToggle
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    residencyMenuBarToggle
                    Spacer(minLength: 0)
                }
                residencyHideDockToggle
                    .padding(.leading, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var residencyMenuBarToggle: some View {
        Toggle("メニューバーに常駐", isOn: $viewModel.isMenuBarResidentEnabled)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(.caption.weight(.medium))
            .fixedSize(horizontal: true, vertical: false)
            .help("メインウィンドウを閉じてもキャプチャとアプリ動作を継続します")
    }

    private var residencyHideDockToggle: some View {
        Toggle("閉じたとき Dock を隠す", isOn: $viewModel.hideDockIconWhenWindowClosed)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.caption)
            .foregroundStyle(viewModel.isMenuBarResidentEnabled ? .primary : .secondary)
            .disabled(!viewModel.isMenuBarResidentEnabled)
            .fixedSize(horizontal: true, vertical: false)
            .help("常駐モードでメインウィンドウを閉じている間、Dock アイコンを非表示にします")
    }

    // MARK: - Notice & Error Banners

    private func noticeBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button {
                viewModel.dismissStatusNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .reportMainWindowLayoutFrame("statusNoticeBanner")
    }

    private func errorBanner(message: String, recoverySuggestion: String?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                if let recoverySuggestion, !recoverySuggestion.isEmpty {
                    Text(recoverySuggestion)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button {
                viewModel.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Footer Controls (Bypass & Start / Stop)

    private var footerActionSection: some View {
        HStack(spacing: 10) {
            bypassButton
            Spacer()
            switch viewModel.inputMode {
            case .liveCapture:
                liveCaptureButton
            case .filePlayback:
                filePlaybackButtons
            }
        }
    }

    private var liveCaptureButton: some View {
        Button {
            viewModel.toggleCapture()
        } label: {
            Label(
                viewModel.isActive ? "停止" : "開始",
                systemImage: viewModel.isActive ? "stop.fill" : "play.fill"
            )
            .frame(minWidth: 132)
        }
        .buttonStyle(.borderedProminent)
        .tint(viewModel.isActive ? .red : .accentColor)
        .controlSize(.large)
    }

    @ViewBuilder
    private var filePlaybackButtons: some View {
        let hasFile = viewModel.hasLoadedAudioFile
        Button {
            viewModel.stopFile()
        } label: {
            Label("停止", systemImage: "stop.fill")
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(!hasFile)

        Button {
            viewModel.toggleFilePlayback()
        } label: {
            Label(
                viewModel.isFilePlaying ? "一時停止" : "再生",
                systemImage: viewModel.isFilePlaying ? "pause.fill" : "play.fill"
            )
            .frame(minWidth: 100)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!hasFile)
    }

    @ViewBuilder
    private var bypassButton: some View {
        let label = Label(
            viewModel.bypass ? "Bypass: ON" : "Bypass",
            systemImage: viewModel.bypass
                ? "arrow.triangle.branch"
                : "slider.horizontal.3"
        )
        .frame(minWidth: 118)

        if viewModel.bypass {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)
            .keyboardShortcut("b", modifiers: .command)
            .help("原音スルーと処理後音声を比較（⌘B）")
        } else {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .keyboardShortcut("b", modifiers: .command)
            .help("原音スルーと処理後音声を比較（⌘B）")
        }
    }
}
