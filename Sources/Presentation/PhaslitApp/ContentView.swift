import AppKit
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var viewModel: PhaslitViewModel
    @Bindable var uiState: MainWindowUIState
    var onRegisterMainWindowOpener: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    var onMainWindowAttached: (@MainActor (NSWindow) -> Void)?
    var onMainWindowClosed: (@MainActor (NSWindow) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @FocusState private var isRootKeyboardFocused: Bool

    init(
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState = MainWindowUIState(),
        onRegisterMainWindowOpener: (@MainActor (@escaping @MainActor () -> Void) -> Void)? = nil,
        onMainWindowAttached: (@MainActor (NSWindow) -> Void)? = nil,
        onMainWindowClosed: (@MainActor (NSWindow) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.uiState = uiState
        self.onRegisterMainWindowOpener = onRegisterMainWindowOpener
        self.onMainWindowAttached = onMainWindowAttached
        self.onMainWindowClosed = onMainWindowClosed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, DesignTokens.Layout.contentHorizontalPadding)
                .frame(minHeight: DesignTokens.Layout.headerHeight)
                .reportMainWindowLayoutFrame("headerSection")
            Divider()
            mainContentArea
            Divider()
            footerActionSection
                .padding(.horizontal, DesignTokens.Layout.contentHorizontalPadding)
                .frame(height: DesignTokens.Layout.footerHeight)
                .reportMainWindowLayoutFrame("footerSection")
        }
        .background(DesignTokens.Surface.window)
        .frame(
            minWidth: MainWindowLayoutMetrics.minWidth,
            idealWidth: MainWindowLayoutMetrics.defaultWidth,
            maxWidth: .infinity,
            minHeight: MainWindowLayoutMetrics.minHeight,
            idealHeight: MainWindowLayoutMetrics.defaultHeight,
            maxHeight: .infinity
        )
        .focusable()
        .focusEffectDisabled()
        .focused($isRootKeyboardFocused)
        .onKeyPress(phases: [.down, .repeat]) { press in
            MainWindowKeyHandler.handleKeyPress(press, viewModel: viewModel, uiState: uiState)
        }
        .fileImporter(
            isPresented: fileImporterPresentedBinding,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadAudioFile(at: url)
            }
        }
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
        .onChange(
            of: KeyboardShortcutFocusContext.hasSwiftUIModalOrPopover(
                viewModel: viewModel,
                uiState: uiState
            )
        ) { wasPresented, isPresented in
            if wasPresented && !isPresented {
                isRootKeyboardFocused = true
            }
        }
        .onAppear {
            isRootKeyboardFocused = true
            viewModel.startObservingProcesses()
            onRegisterMainWindowOpener? {
                openWindow(id: PhaslitApp.mainWindowID)
            }
        }
    }

    // MARK: - Header & Status

    private var headerSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                headerBrand
                    .fixedSize(horizontal: true, vertical: false)
                    .reportMainWindowLayoutFrame("headerBrand")
                Spacer(minLength: DesignTokens.Spacing.md)
                inputModePicker
                    .frame(width: 210)
                    .reportMainWindowLayoutFrame("headerInputModePicker")
                Spacer(minLength: DesignTokens.Spacing.md)
                StatusBadge(status: viewModel.operationalStatus)
                    .reportMainWindowLayoutFrame("headerStatusBadge")
                settingsButton
                    .reportMainWindowLayoutFrame("headerSettingsButton")
            }
            .frame(maxWidth: .infinity)
            .frame(height: DesignTokens.Layout.headerHeight)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    headerBrand
                    Spacer()
                    StatusBadge(status: viewModel.operationalStatus)
                    settingsButton
                }
                inputModePicker
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
            .frame(maxWidth: .infinity)
        }
    }

    private var headerBrand: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Phaslit")
                .font(DesignTokens.Typography.windowTitle)
            Text(PhaslitL10n.string("header.subtitle"))
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var settingsButton: some View {
        Button {
            openSettings()
        } label: {
            Image(systemName: "gearshape")
                .font(.subheadline)
        }
        .buttonStyle(.borderless)
        .help(PhaslitL10n.string("header.settings.help"))
        .accessibilityLabel(PhaslitL10n.string("header.settings.accessibility"))
    }

    // MARK: - Main Responsive Content

    private var mainContentArea: some View {
        GeometryReader { viewport in
            let contentWidth = max(
                1,
                viewport.size.width - MainWindowLayoutMetrics.contentHorizontalPadding * 2
            )
            let isTwoColumn = MainWindowLayoutMetrics.isTwoColumn(contentWidth: contentWidth)
            let bodyInnerHeight = max(
                1,
                viewport.size.height - MainWindowLayoutMetrics.contentVerticalPadding * 2
            )
            let spectrumCardHeight =
                isTwoColumn
                ? DesignTokens.Layout.spectrumCardHeight(forViewportHeight: viewport.size.height)
                : DesignTokens.Layout.minSpectrumCardHeight

            ScrollView(.vertical) {
                AdaptiveTwoColumnLayout(
                    fixedTwoColumnHeight: isTwoColumn ? bodyInnerHeight : nil
                ) {
                    leadingColumn(
                        isTwoColumn: isTwoColumn,
                        spectrumCardHeight: spectrumCardHeight
                    )
                    trailingColumn(
                        isTwoColumn: isTwoColumn,
                        availableHeight: bodyInnerHeight
                    )
                }
                .padding(.horizontal, MainWindowLayoutMetrics.contentHorizontalPadding)
                .padding(.vertical, MainWindowLayoutMetrics.contentVerticalPadding)
                .frame(width: viewport.size.width, alignment: .topLeading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(isTwoColumn)
            .overlay(alignment: isTwoColumn ? .bottomTrailing : .bottom) {
                floatingOverlayLayer(isTwoColumn: isTwoColumn, viewportWidth: viewport.size.width)
            }
        }
        .overlay {
            if viewModel.filePlaybackUIState.isDropTargeted {
                fileDropOverlay
            }
        }
    }

    @ViewBuilder
    private func floatingOverlayLayer(isTwoColumn: Bool, viewportWidth: CGFloat) -> some View {
        let notice = effectiveStatusNotice
        let error = effectiveErrorMessage
        let recovery = effectiveErrorRecoverySuggestion
        let availableUpdate = viewModel.visibleAvailableUpdateNotice
        let maxWidth =
            isTwoColumn
            ? DesignTokens.Layout.overlayMaxWidth
            : max(200, viewportWidth - DesignTokens.Spacing.md * 2)

        FloatingNoticeOverlay(
            statusNotice: notice,
            errorMessage: error,
            errorRecoverySuggestion: recovery,
            availableUpdate: availableUpdate,
            maxWidth: maxWidth,
            uiState: uiState.noticeOverlayState,
            onDismissNotice: {
                viewModel.dismissStatusNotice()
                viewModel.inputMonitor.dismissStatusNotice()
            },
            onDismissError: {
                viewModel.dismissError()
                viewModel.inputMonitor.dismissError()
            },
            onOpenUpdateReleasePage: {
                viewModel.openAvailableUpdateReleasePage()
            },
            onDismissUpdateNotice: {
                viewModel.dismissUpdateNotice()
            }
        )
        .padding(notice != nil || error != nil || availableUpdate != nil ? DesignTokens.Spacing.md : 0)
        .zIndex(10)
    }

    private var effectiveStatusNotice: String? {
        if let notice = viewModel.statusNotice, !notice.isEmpty {
            return notice
        }
        if let monitorNotice = viewModel.inputMonitor.statusNotice, !monitorNotice.isEmpty {
            return monitorNotice
        }
        return nil
    }

    private var effectiveErrorMessage: String? {
        if !viewModel.shouldShowPermissionGuidance,
            let error = viewModel.errorMessage, !error.isEmpty
        {
            return error
        }
        if !viewModel.inputMonitor.shouldShowPermissionGuidance,
            let monitorError = viewModel.inputMonitor.errorMessage, !monitorError.isEmpty
        {
            return monitorError
        }
        return nil
    }

    private var effectiveErrorRecoverySuggestion: String? {
        if !viewModel.shouldShowPermissionGuidance,
            let error = viewModel.errorMessage, !error.isEmpty
        {
            return viewModel.errorRecoverySuggestion
        }
        if !viewModel.inputMonitor.shouldShowPermissionGuidance,
            let monitorError = viewModel.inputMonitor.errorMessage, !monitorError.isEmpty
        {
            return viewModel.inputMonitor.errorRecoverySuggestion
        }
        return nil
    }

    private func leadingColumn(isTwoColumn: Bool, spectrumCardHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Layout.sectionSpacing) {
            visualizationSection(expandsVertically: isTwoColumn)
                .frame(height: spectrumCardHeight)
                .reportMainWindowLayoutFrame("spectrumSection")

            sourceOrTransportDock
                .reportMainWindowLayoutFrame("sourceDockSection")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var sourceOrTransportDock: some View {
        switch viewModel.inputMode {
        case .liveCapture:
            if viewModel.shouldShowPermissionGuidance {
                PermissionGuidanceView(
                    detailMessage: viewModel.errorMessage,
                    onOpenSettings: { viewModel.openAudioCaptureSettings() },
                    onRetry: { viewModel.retryAfterPermissionGrant() }
                )
                .frame(height: DesignTokens.Layout.sourceDockHeight)
            } else {
                sourceSection
                    .frame(height: DesignTokens.Layout.sourceDockHeight)
            }
        case .filePlayback:
            FilePlaybackSectionView(viewModel: viewModel)
        }
    }

    private func trailingColumn(isTwoColumn: Bool, availableHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            inspectorTabBar

            if isTwoColumn {
                ScrollView(.vertical) {
                    inspectorTabContent
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                inspectorTabContent
            }
        }
        .frame(
            maxWidth: .infinity,
            minHeight: isTwoColumn ? availableHeight : nil,
            maxHeight: isTwoColumn ? availableHeight : nil,
            alignment: .topLeading
        )
    }

    private var inspectorTabBar: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            inspectorTabButton(.spatialDSP)
            inspectorTabButton(.inputMonitor)
        }
        .padding(3)
        .background(
            DesignTokens.Surface.tabTrack(for: colorScheme),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control + 2)
        )
        .reportMainWindowLayoutFrame("inspectorTabBar")
    }

    private func inspectorTabButton(_ tab: MainInspectorTab) -> some View {
        let isSelected = uiState.selectedInspectorTab == tab
        return Button {
            uiState.selectedInspectorTab = tab
        } label: {
            HStack(spacing: DesignTokens.Spacing.xxs) {
                Text(tab.label)
                    .font(DesignTokens.Typography.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                if tab == .inputMonitor {
                    inputMonitorTabIndicator
                }
            }
            .frame(maxWidth: .infinity, minHeight: 16)
            .padding(.vertical, 5)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .background(
                isSelected ? DesignTokens.Surface.tabSelected(for: colorScheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control)
                        .strokeBorder(
                            DesignTokens.Surface.tabSelectedBorder(for: colorScheme),
                            lineWidth: DesignTokens.Radius.borderWidth
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control))
            .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 1, y: 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .reportMainWindowLayoutFrame(tab == .spatialDSP ? "inspectorTabSpatialDSP" : "inspectorTabInputMonitor")
    }

    @ViewBuilder
    private var inputMonitorTabIndicator: some View {
        let monitor = viewModel.inputMonitor
        if monitor.isReconfiguring {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 10, height: 10)
        } else if monitor.isRunning {
            Circle()
                .fill(monitor.levelDisplay.isClipping ? DesignTokens.Status.error : DesignTokens.Status.active)
                .frame(width: 6, height: 6)
        }
        if monitor.shouldShowPermissionGuidance || monitor.hasFeedbackRisk {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundStyle(DesignTokens.Status.warning)
        }
    }

    @ViewBuilder
    private var inspectorTabContent: some View {
        switch uiState.selectedInspectorTab {
        case .spatialDSP:
            spatialDSPInspectorCard
        case .inputMonitor:
            InputMonitorSectionView(monitor: viewModel.inputMonitor)
        }
    }

    private var fileDropOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                .fill(DesignTokens.Surface.elevatedMaterial)
                .opacity(0.82)
                .overlay {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.overlay)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                .padding(DesignTokens.Spacing.md)

            Label(PhaslitL10n.string("filePlayback.dropOverlay"), systemImage: "waveform.badge.plus")
                .font(DesignTokens.Typography.parameterLabel)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .background(DesignTokens.Surface.elevatedMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: DesignTokens.Radius.borderWidth)
                }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Input Mode

    private var inputModePicker: some View {
        Picker(PhaslitL10n.string("inputMode.pickerLabel"), selection: inputModeBinding) {
            Text(PhaslitL10n.string("inputMode.liveCapture")).tag(AudioInputMode.liveCapture)
            Text(PhaslitL10n.string("inputMode.filePlayback")).tag(AudioInputMode.filePlayback)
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

    private var fileImporterPresentedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.filePlaybackUIState.isImporterPresented },
            set: { viewModel.filePlaybackUIState.isImporterPresented = $0 }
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

    // MARK: - Audio Source Selection (Live Dock)

    private var sourceSection: some View {
        SurfaceCard(
            horizontalPadding: DesignTokens.Spacing.md,
            verticalPadding: DesignTokens.Spacing.md
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                SectionHeader(PhaslitL10n.string("source.title")) {
                    Button {
                        viewModel.refreshProcesses()
                    } label: {
                        Label(PhaslitL10n.string("source.refresh"), systemImage: "arrow.clockwise")
                            .font(DesignTokens.Typography.caption)
                    }
                    .buttonStyle(.borderless)
                }

                Picker(PhaslitL10n.string("source.title"), selection: sourceSelectionBinding) {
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
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                TransposeControlView(
                    transpose: viewModel.livePitchTranspose,
                    isTransposeEnabled: viewModel.isLivePitchTransposeEnabled,
                    onToggleEnabled: { viewModel.setLivePitchTransposeEnabled($0) },
                    onChange: { viewModel.setLivePitchTranspose($0) },
                    onStep: { viewModel.stepLivePitchTranspose(by: $0) },
                    onReset: { viewModel.resetLivePitchTranspose() }
                )

                Spacer(minLength: 0)

                liveStatusLine
                    .frame(height: 18, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var liveStatusLine: some View {
        if viewModel.isReconfiguring {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(PhaslitL10n.string("live.status.reconfiguring"))
                    .lineLimit(1)
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
        } else if let sourceName = viewModel.activeSourceName {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Label(sourceName, systemImage: "waveform")
                    .lineLimit(1)
                if let sampleRateText = viewModel.activeOutputSampleRateText {
                    Spacer(minLength: DesignTokens.Spacing.xxs)
                    Text(sampleRateText)
                        .font(DesignTokens.Typography.numericCaption)
                }
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
        } else {
            Text(PhaslitL10n.string("live.status.idleHint"))
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var sourceSelectionBinding: Binding<String> {
        Binding(
            get: { viewModel.selectedSourceOptionID },
            set: { viewModel.selectSource(optionID: $0) }
        )
    }

    // MARK: - Visualization Section

    private func visualizationSection(expandsVertically: Bool) -> some View {
        SurfaceCard(
            horizontalPadding: DesignTokens.Spacing.md,
            verticalPadding: DesignTokens.Spacing.sm
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                SectionHeader(PhaslitL10n.string("spectrum.title")) {
                    Picker(PhaslitL10n.string("spectrum.modePickerLabel"), selection: $viewModel.visualizationMode) {
                        ForEach(SpatialVisualizationMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 150)
                }
                .reportMainWindowLayoutFrame("spectrumHeader")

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
                        minPlotHeight: MainWindowLayoutMetrics.spectrumMapMinHeight,
                        expandsVertically: expandsVertically,
                        inputMode: viewModel.inputMode
                    )
                case .curve1D:
                    SpatialFieldMeterView(
                        parameters: viewModel.parameters,
                        isRunning: viewModel.isRunning,
                        onResetPan: { viewModel.resetPan() },
                        minPlotHeight: MainWindowLayoutMetrics.spectrumMapMinHeight,
                        expandsVertically: expandsVertically
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Spatial DSP Inspector Tab

    private var spatialDSPInspectorCard: some View {
        SurfaceCard(
            horizontalPadding: DesignTokens.Spacing.md,
            verticalPadding: 10
        ) {
            VStack(alignment: .leading, spacing: 5) {
                PresetBarView(viewModel: viewModel)

                Divider()

                HStack(spacing: 0) {
                    HStack(spacing: DesignTokens.Spacing.xxs) {
                        Text(PhaslitL10n.string("spatial.axis.title"))
                            .font(DesignTokens.Typography.parameterLabel)
                            .lineLimit(1)
                            .fixedSize()
                        Picker(PhaslitL10n.string("spatial.axis.title"), selection: $viewModel.axis) {
                            Text(PhaslitL10n.string("spatial.axis.space")).tag(SpatialSlitAxis.space)
                            Text(PhaslitL10n.string("spatial.axis.motion")).tag(SpatialSlitAxis.motion)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(maxWidth: 124)
                        .help(PhaslitL10n.string("spatial.axis.help"))
                    }

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    HStack(spacing: DesignTokens.Spacing.xxs) {
                        Text(PhaslitL10n.string("spatial.mode.title"))
                            .font(DesignTokens.Typography.parameterLabel)
                            .lineLimit(1)
                            .fixedSize()
                        Picker(PhaslitL10n.string("spatial.mode.title"), selection: $viewModel.mode) {
                            Text(PhaslitL10n.string("spatial.mode.isolate")).tag(SpatialIsolationMode.isolate)
                            Text(PhaslitL10n.string("spatial.mode.cut")).tag(SpatialIsolationMode.cut)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(maxWidth: 124)
                    }
                }

                ParameterSliderRow(
                    label: viewModel.slitPositionLabel,
                    value: $viewModel.pan,
                    in: SpatialParameters.panRange,
                    formattedValue: viewModel.formattedSlitPosition,
                    valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                    isDefault: viewModel.isPanCentered,
                    resetTitle: viewModel.slitPositionResetTitle,
                    resetHelp: viewModel.slitPositionResetHelp,
                    onReset: { viewModel.resetPan() }
                )

                ParameterSliderRow(
                    label: PhaslitL10n.string("spatial.width.title"),
                    value: $viewModel.width,
                    in: SpatialParameters.widthRange,
                    formattedValue: viewModel.formattedWidth,
                    valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                    isDefault: false
                )

                ParameterSliderRow(
                    label: PhaslitL10n.string("spatial.depth.title"),
                    value: $viewModel.depth,
                    in: SpatialParameters.depthRange,
                    formattedValue: viewModel.formattedDepth,
                    valueMinWidth: DesignTokens.Typography.NumericMinWidth.pan,
                    isDefault: false
                )

                ParameterSliderRow(
                    label: PhaslitL10n.string("spatial.gain.title"),
                    value: $viewModel.makeupGainDb,
                    in: SpatialParameters.makeupGainRange,
                    formattedValue: viewModel.formattedMakeupGain,
                    valueMinWidth: DesignTokens.Typography.NumericMinWidth.gain,
                    isDefault: viewModel.isMakeupGainDefault,
                    resetTitle: "0 dB",
                    resetHelp: PhaslitL10n.string("spatial.gain.resetHelp"),
                    onReset: { viewModel.resetMakeupGain() },
                    accessibilityLabel: PhaslitL10n.string("spatial.gain.accessibility")
                )
                .help(PhaslitL10n.string("spatial.gain.help"))

                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(PhaslitL10n.string("spatial.monoMonitor.title"))
                            .font(DesignTokens.Typography.parameterLabel)
                        Text(PhaslitL10n.string("spatial.monoMonitor.subtitle"))
                            .font(DesignTokens.Typography.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: DesignTokens.Spacing.xxs)
                    Toggle(PhaslitL10n.string("spatial.monoMonitor.title"), isOn: $viewModel.monoMonitor)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }

                Divider()

                frequencyFilterBlock
            }
        }
    }

    // MARK: - Always-Expanded Frequency Band Filter (HPF / LPF)

    private var frequencyFilterBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(PhaslitL10n.string("filter.title")) {
                Button(PhaslitL10n.string("common.reset")) {
                    viewModel.resetFilters()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isFilterDefault)
                .help(PhaslitL10n.string("filter.reset.help"))
            }

            frequencyControlRow(
                title: PhaslitL10n.string("filter.hpf.title"),
                isEnabled: $viewModel.hpfEnabled,
                sliderValue: $viewModel.hpfSliderValue,
                formattedFrequency: viewModel.formattedHPFFrequency,
                helpText: PhaslitL10n.string("filter.hpf.help")
            )

            frequencyControlRow(
                title: PhaslitL10n.string("filter.lpf.title"),
                isEnabled: $viewModel.lpfEnabled,
                sliderValue: $viewModel.lpfSliderValue,
                formattedFrequency: viewModel.formattedLPFFrequency,
                helpText: PhaslitL10n.string("filter.lpf.help")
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

    private func frequencyControlRow(
        title: String,
        isEnabled: Binding<Bool>,
        sliderValue: Binding<Double>,
        formattedFrequency: String,
        helpText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(title)
                    .font(DesignTokens.Typography.parameterLabel)
                Spacer()
                Text(formattedFrequency)
                    .font(DesignTokens.Typography.numericCaption)
                    .foregroundStyle(isEnabled.wrappedValue ? .primary : .secondary)
                    .frame(minWidth: DesignTokens.Typography.NumericMinWidth.frequency, alignment: .trailing)
                Toggle(title, isOn: isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help(helpText)
            }

            Slider(value: sliderValue, in: 0.0...1.0)
                .controlSize(.small)
                .opacity(isEnabled.wrappedValue ? 1.0 : 0.55)
        }
    }

    // MARK: - Footer Controls (Bypass, Output Quick Picker + Latency, Primary Action)

    private var footerActionSection: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            bypassButton
                .reportMainWindowLayoutFrame("footerBypassButton")

            footerOutputAndLatencyCluster
                .frame(maxWidth: .infinity)

            primaryActionButton
                .reportMainWindowLayoutFrame("footerPrimaryActionButton")
        }
    }

    private var footerOutputAndLatencyCluster: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "speaker.wave.2")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)

            Picker(PhaslitL10n.string("outputDevice.label"), selection: outputDeviceSelectionBinding) {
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
            .frame(maxWidth: 260)
            .reportMainWindowLayoutFrame("footerOutputPicker")

            Button {
                viewModel.refreshOutputDevices()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(DesignTokens.Typography.caption)
            }
            .buttonStyle(.borderless)
            .help(PhaslitL10n.string("outputDevice.refresh.help"))
            .accessibilityLabel(PhaslitL10n.string("outputDevice.refresh.help"))

            Group {
                if let latencyPresentation = viewModel.latencyPresentation {
                    LatencyBadgeView(
                        presentation: latencyPresentation,
                        uiState: viewModel.latencyUIState,
                        fixedWidth: DesignTokens.Layout.footerLatencyPillWidth,
                        fixedHeight: DesignTokens.Layout.footerLatencyPillHeight
                    )
                } else {
                    standbyLatencyPill
                }
            }
            .reportMainWindowLayoutFrame("footerLatencyPill")
        }
        .reportMainWindowLayoutFrame("footerOutputAndLatencyCluster")
    }

    private var standbyLatencyPill: some View {
        let rateText: String = {
            if let rate = viewModel.effectiveOutputDevice?.sampleRate, rate > 0 {
                return PhaslitViewModel.formatSampleRate(rate)
            }
            return PhaslitL10n.string("latency.standby")
        }()

        return HStack(spacing: 3) {
            Image(systemName: "clock")
                .font(.caption2)
            Text(rateText)
                .font(DesignTokens.Typography.numericCaption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, DesignTokens.Spacing.xs)
        .padding(.vertical, 2)
        .frame(
            width: DesignTokens.Layout.footerLatencyPillWidth,
            height: DesignTokens.Layout.footerLatencyPillHeight,
            alignment: .center
        )
        .background(.quaternary.opacity(0.6), in: Capsule())
        .help(viewModel.fftPresetHelpText)
    }

    private var outputDeviceSelectionBinding: Binding<String> {
        Binding(
            get: { viewModel.selectedOutputDeviceOptionID },
            set: { viewModel.selectOutputDevice(optionID: $0) }
        )
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        switch viewModel.inputMode {
        case .liveCapture:
            Button {
                viewModel.toggleCapture()
            } label: {
                Label(
                    PhaslitL10n.string(viewModel.isActive ? "transport.stop" : "transport.start"),
                    systemImage: viewModel.isActive ? "stop.fill" : "play.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isActive ? DesignTokens.Status.error : .accentColor)
            .controlSize(.large)
            .frame(width: DesignTokens.Layout.primaryActionWidth)
            .help(PhaslitL10n.string(viewModel.isActive ? "transport.live.stop.help" : "transport.live.start.help"))

        case .filePlayback:
            Button {
                viewModel.toggleFilePlayback()
            } label: {
                Label(
                    PhaslitL10n.string(viewModel.isFilePlaying ? "transport.pause" : "transport.play"),
                    systemImage: viewModel.isFilePlaying ? "pause.fill" : "play.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!viewModel.hasLoadedAudioFile)
            .frame(width: DesignTokens.Layout.primaryActionWidth)
            .help(
                PhaslitL10n.string(viewModel.isFilePlaying ? "transport.file.pause.help" : "transport.file.play.help"))
        }
    }

    @ViewBuilder
    private var bypassButton: some View {
        let label = Label(
            PhaslitL10n.string(viewModel.bypass ? "transport.bypassOn" : "transport.bypass"),
            systemImage: viewModel.bypass
                ? "arrow.triangle.branch"
                : "slider.horizontal.3"
        )
        .frame(maxWidth: .infinity)

        if viewModel.bypass {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Status.bypass)
            .controlSize(.large)
            .frame(width: DesignTokens.Layout.bypassButtonWidth)
            .help(PhaslitL10n.string("transport.bypass.help"))
        } else {
            Button {
                viewModel.toggleBypass()
            } label: {
                label
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .frame(width: DesignTokens.Layout.bypassButtonWidth)
            .help(PhaslitL10n.string("transport.bypass.help"))
        }
    }
}
