import PhaslitApplication
import PhaslitLocalization
import SwiftUI

/// Menu bar icon label reflecting capture and bypass state via SF Symbols.
struct MenuBarStatusLabelView: View {
    let viewModel: PhaslitViewModel

    var body: some View {
        let presentation = viewModel.menuBarIconPresentation
        Label(presentation.accessibilityLabel, systemImage: presentation.systemImageName)
    }
}

/// Native macOS menu bar quick-action menu for resident background operation.
struct MenuBarMenuContentView: View {
    @Bindable var viewModel: PhaslitViewModel
    let onOpenMainWindow: (@escaping @MainActor () -> Void) -> Void
    let onOpenSettings: (@escaping @MainActor () -> Void) -> Void
    let onCheckForUpdates: ((@escaping @MainActor () -> Void) -> Void)?
    let onQuit: @MainActor () -> Void

    init(
        viewModel: PhaslitViewModel,
        onOpenMainWindow: @escaping (@escaping @MainActor () -> Void) -> Void,
        onOpenSettings: @escaping (@escaping @MainActor () -> Void) -> Void,
        onCheckForUpdates: ((@escaping @MainActor () -> Void) -> Void)? = nil,
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.viewModel = viewModel
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        self.onQuit = onQuit
    }

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        statusSection
        Divider()
        captureControlSection
        Divider()
        inputMonitorSection
        Divider()
        residencySettingsSection
        Divider()
        windowAndQuitSection
    }

    // MARK: - Sections

    @ViewBuilder
    private var statusSection: some View {
        Text("Phaslit — \(viewModel.menuBarIconPresentation.statusSummary)")
        Text(PhaslitL10n.format("menuBar.status.source", viewModel.menuBarSourceSummary))

        if let outputDeviceName = viewModel.activeOutputDeviceName {
            if let sampleRateText = viewModel.activeOutputSampleRateText {
                Text(PhaslitL10n.format("menuBar.status.outputWithRate", outputDeviceName, sampleRateText))
            } else {
                Text(PhaslitL10n.format("menuBar.status.output", outputDeviceName))
            }
        }

        if let compactLatency = viewModel.compactLatencyText {
            Text(PhaslitL10n.format("menuBar.status.latency", compactLatency))
        }

        if viewModel.shouldShowPermissionGuidance {
            Text(PhaslitL10n.string("menuBar.status.audioPermissionRequired"))
        } else if let errorMessage = viewModel.errorMessage {
            Text(PhaslitL10n.format("menuBar.status.error", errorMessage))
        }
    }

    @ViewBuilder
    private var captureControlSection: some View {
        switch viewModel.inputMode {
        case .liveCapture:
            Button {
                viewModel.toggleCapture()
            } label: {
                Label(
                    PhaslitL10n.string(viewModel.isActive ? "transport.stop" : "transport.start"),
                    systemImage: viewModel.isActive ? "stop.fill" : "play.fill"
                )
            }
        case .filePlayback:
            Button {
                viewModel.toggleFilePlayback()
            } label: {
                Label(
                    PhaslitL10n.string(viewModel.isFilePlaying ? "transport.pause" : "transport.play"),
                    systemImage: viewModel.isFilePlaying ? "pause.fill" : "play.fill"
                )
            }
            .disabled(!viewModel.hasLoadedAudioFile)

            Button {
                viewModel.returnToStart()
            } label: {
                Label(PhaslitL10n.string("transport.returnToStart"), systemImage: "backward.end.fill")
            }
            .disabled(!viewModel.hasLoadedAudioFile)
        }

        Toggle(isOn: $viewModel.bypass) {
            Label(
                PhaslitL10n.string(viewModel.bypass ? "transport.bypassOn" : "transport.bypass"),
                systemImage: viewModel.bypass ? "arrow.triangle.branch" : "slider.horizontal.3"
            )
        }

        Menu(PhaslitL10n.format("menuBar.preset.menu", viewModel.menuBarPresetLabel)) {
            Section(PhaslitL10n.string("preset.section.builtIn")) {
                ForEach(viewModel.builtInPresets) { preset in
                    Toggle(isOn: presetToggleBinding(for: preset)) {
                        Text(preset.name)
                    }
                }
            }

            if !viewModel.userPresets.isEmpty {
                Divider()
                Section(PhaslitL10n.string("preset.section.user")) {
                    ForEach(viewModel.userPresets) { preset in
                        Toggle(isOn: presetToggleBinding(for: preset)) {
                            Text(preset.name)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var inputMonitorSection: some View {
        Toggle(isOn: inputMonitorToggleBinding) {
            Label(
                viewModel.inputMonitor.menuBarToggleLabel,
                systemImage: viewModel.inputMonitor.isActive ? "mic.fill" : "mic"
            )
        }
        .disabled(viewModel.inputMonitor.isRequestingPermission)

        if let detail = viewModel.inputMonitor.menuBarStatusDetail {
            Text(detail)
        }

        if viewModel.inputMonitor.shouldShowPermissionGuidance {
            Button {
                viewModel.inputMonitor.openMicrophoneSettings()
            } label: {
                Label(PhaslitL10n.string("menuBar.inputMonitor.openMicSettings"), systemImage: "gearshape")
            }
        }
    }

    @ViewBuilder
    private var residencySettingsSection: some View {
        Toggle(PhaslitL10n.string("settings.general.menuBarResident.title"), isOn: $viewModel.isMenuBarResidentEnabled)
        Toggle(
            PhaslitL10n.string("settings.general.hideDockOnClose.title"), isOn: $viewModel.hideDockIconWhenWindowClosed
        )
        .disabled(!viewModel.isMenuBarResidentEnabled)
    }

    @ViewBuilder
    private var windowAndQuitSection: some View {
        Button {
            onOpenMainWindow {
                openWindow(id: PhaslitApp.mainWindowID)
            }
        } label: {
            Label(PhaslitL10n.string("menuBar.openMainWindow"), systemImage: "macwindow")
        }

        if let update = viewModel.availableUpdate {
            Button {
                viewModel.openAvailableUpdateReleasePage()
            } label: {
                Label(
                    PhaslitL10n.format("menuBar.update.available", update.tagName),
                    systemImage: "arrow.down.circle.fill"
                )
            }
        } else {
            Button {
                if let onCheckForUpdates {
                    onCheckForUpdates {
                        openSettings()
                    }
                } else {
                    viewModel.checkForUpdates(isUserInitiated: true)
                }
            } label: {
                Label(
                    PhaslitL10n.string(
                        viewModel.isCheckingForUpdates
                            ? "settings.general.updates.status.checking"
                            : "menuBar.update.check"
                    ),
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
            .disabled(viewModel.isCheckingForUpdates)
        }

        Button {
            onOpenSettings {
                openSettings()
            }
        } label: {
            Label(PhaslitL10n.string("menuBar.settings"), systemImage: "gearshape")
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Button {
            onQuit()
        } label: {
            Label(PhaslitL10n.string("menuBar.quit"), systemImage: "power")
        }
        .keyboardShortcut("q")
    }

    private var inputMonitorToggleBinding: Binding<Bool> {
        Binding(
            get: { viewModel.inputMonitor.isMonitoringToggleOn },
            set: { viewModel.inputMonitor.setMonitoringEnabled($0) }
        )
    }

    private func presetToggleBinding(for preset: SpatialPreset) -> Binding<Bool> {
        Binding(
            get: { viewModel.selectedPresetID == preset.id },
            set: { _ in
                viewModel.applyPreset(id: preset.id)
            }
        )
    }
}
