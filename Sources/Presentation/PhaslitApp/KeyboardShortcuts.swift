import AppKit
import PhaslitApplication
import PhaslitLocalization
import SwiftUI

/// Logical keyboard shortcut actions supported by the main window and app menu bar
/// (`docs/design.md` Section 6.3).
enum KeyboardShortcutAction: Equatable, Sendable {
    case togglePrimaryTransport
    case toggleBypass
    case seekFile(delta: TimeInterval)
    case setLoopPointA
    case setLoopPointB
    case toggleLoopEnabled
    case clearLoopPoints
    case stepPlaybackRate(delta: Float)
    case resetPlaybackRate
    case toggleInputMonitorMute
    case applyPresetSlot(Int)
    case openAudioFile
}

/// Snapshot of responder focus and modal presentation state used to guard single-key shortcuts
/// so text editing, sheets/popovers, and Full Keyboard Access controls are never hijacked.
struct KeyboardShortcutFocusContext: Equatable, Sendable {
    var isTextInputFocused: Bool
    var isInteractiveControlFocused: Bool
    var isDirectionalControlFocused: Bool
    var isModalOrPopoverPresented: Bool

    static let none = Self(
        isTextInputFocused: false,
        isInteractiveControlFocused: false,
        isDirectionalControlFocused: false,
        isModalOrPopoverPresented: false
    )

    /// Common guard shared by all unmodified single-key shortcuts.
    var blocksAllSingleKeyShortcuts: Bool {
        isTextInputFocused || isModalOrPopoverPresented
    }

    /// Checks whether any SwiftUI sheet, alert, popover, or file importer owned by the main window is presented.
    @MainActor
    static func hasSwiftUIModalOrPopover(
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState
    ) -> Bool {
        viewModel.presetUIState.activeSheet != nil
            || viewModel.presetUIState.presetPendingDeletion != nil
            || viewModel.presetUIState.managerRenamingPreset != nil
            || viewModel.presetUIState.managerDeletingPreset != nil
            || viewModel.filePlaybackUIState.isImporterPresented
            || uiState.noticeOverlayState.isErrorDetailPresented
            || viewModel.latencyUIState.isBreakdownPresented
            || viewModel.inputMonitor.latencyUIState.isBreakdownPresented
    }

    /// Captures the live AppKit responder and SwiftUI modal/popover state for `window`.
    @MainActor
    static func current(
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState,
        window: NSWindow? = NSApp?.keyWindow,
        hasModalWindow: Bool = NSApp?.modalWindow != nil
    ) -> Self {
        let responderFlags = inspectResponder(window?.firstResponder)
        let hasAppKitModal =
            hasModalWindow || (window?.attachedSheet != nil) || (window?.isSheet == true) || (window?.parent != nil)
        let hasSwiftUIModal = hasSwiftUIModalOrPopover(viewModel: viewModel, uiState: uiState)

        return Self(
            isTextInputFocused: responderFlags.isTextInput,
            isInteractiveControlFocused: responderFlags.isInteractiveControl,
            isDirectionalControlFocused: responderFlags.isDirectionalControl,
            isModalOrPopoverPresented: hasAppKitModal || hasSwiftUIModal
        )
    }

    /// Classifies an AppKit `NSResponder` for single-key shortcut focus guards.
    @MainActor
    static func inspectResponder(
        _ responder: NSResponder?
    ) -> (isTextInput: Bool, isInteractiveControl: Bool, isDirectionalControl: Bool) {
        guard let responder else {
            return (false, false, false)
        }

        if responder is NSText || responder is NSComboBox {
            return (true, true, true)
        }

        if let textField = responder as? NSTextField {
            let isEditableOrSelectable = textField.isEditable || textField.isSelectable
            return (isEditableOrSelectable, isEditableOrSelectable, isEditableOrSelectable)
        }

        if responder is NSControl {
            return (false, true, true)
        }

        if responder is NSTableView || responder is NSCollectionView {
            return (false, true, true)
        }

        return (false, false, false)
    }
}

/// Single-key shortcut resolver and dispatcher for `ContentView` (`onKeyPress`, macOS 14+).
enum MainWindowKeyHandler {
    static let defaultSeekStep: TimeInterval = 5.0
    static let largeSeekStep: TimeInterval = 15.0
    static let fineSeekStep: TimeInterval = 1.0

    private static let relevantModifierMask: EventModifiers = [.command, .control, .option, .shift]

    /// Resolves a key press into a single-key `KeyboardShortcutAction`, returning `nil` when guarded
    /// or not mapped to a single-key shortcut.
    static func resolveSingleKeyAction(
        key: KeyEquivalent,
        characters: String,
        modifiers: EventModifiers,
        phase: KeyPress.Phases,
        focusContext: KeyboardShortcutFocusContext
    ) -> KeyboardShortcutAction? {
        guard !focusContext.blocksAllSingleKeyShortcuts else {
            return nil
        }

        let relevantModifiers = modifiers.intersection(relevantModifierMask)

        if key == .leftArrow || key == .rightArrow {
            guard phase.contains(.down) || phase.contains(.repeat) else {
                return nil
            }
            guard !focusContext.isDirectionalControlFocused else {
                return nil
            }
            let direction: TimeInterval = key == .leftArrow ? -1.0 : 1.0
            switch relevantModifiers {
            case []:
                return .seekFile(delta: direction * defaultSeekStep)
            case [.shift]:
                return .seekFile(delta: direction * largeSeekStep)
            case [.option]:
                return .seekFile(delta: direction * fineSeekStep)
            default:
                return nil
            }
        }

        // Toggle and trigger single-key shortcuts fire on initial key-down only (no key repeat)
        // and require no Command/Control/Option/Shift modifiers.
        guard phase.contains(.down), !phase.contains(.repeat), relevantModifiers.isEmpty else {
            return nil
        }

        if key == .space || characters == " " {
            guard !focusContext.isInteractiveControlFocused else {
                return nil
            }
            return .togglePrimaryTransport
        }

        let normalized = normalizedSingleCharacter(key: key, characters: characters)
        switch normalized {
        case "b":
            return .toggleBypass
        case "i":
            return .setLoopPointA
        case "o":
            return .setLoopPointB
        case "l":
            return .toggleLoopEnabled
        case "m":
            return .toggleInputMonitorMute
        default:
            return nil
        }
    }

    /// Evaluates and executes a SwiftUI `KeyPress` against `viewModel` and `uiState`.
    @MainActor
    static func handleKeyPress(
        _ press: KeyPress,
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState,
        window: NSWindow? = NSApp?.keyWindow
    ) -> KeyPress.Result {
        let focusContext = KeyboardShortcutFocusContext.current(
            viewModel: viewModel,
            uiState: uiState,
            window: window
        )
        guard
            let action = resolveSingleKeyAction(
                key: press.key,
                characters: press.characters,
                modifiers: press.modifiers,
                phase: press.phase,
                focusContext: focusContext
            )
        else {
            return .ignored
        }
        return perform(action, viewModel: viewModel) ? .handled : .ignored
    }

    /// Executes a resolved `KeyboardShortcutAction`, returning whether the action was applicable
    /// in the current mode and state.
    @MainActor
    @discardableResult
    static func perform(
        _ action: KeyboardShortcutAction,
        viewModel: PhaslitViewModel,
        onOpenAudioFile: (@MainActor () -> Void)? = nil
    ) -> Bool {
        switch action {
        case .togglePrimaryTransport:
            return viewModel.togglePrimaryTransport()

        case .toggleBypass:
            viewModel.toggleBypass()
            return true

        case .seekFile(let delta):
            guard viewModel.inputMode == .filePlayback, viewModel.hasLoadedAudioFile else {
                return false
            }
            viewModel.seekFile(by: delta)
            return true

        case .setLoopPointA:
            guard viewModel.inputMode == .filePlayback, viewModel.hasLoadedAudioFile else {
                return false
            }
            viewModel.setLoopPointA()
            return true

        case .setLoopPointB:
            guard viewModel.inputMode == .filePlayback, viewModel.hasLoadedAudioFile else {
                return false
            }
            viewModel.setLoopPointB()
            return true

        case .toggleLoopEnabled:
            guard viewModel.inputMode == .filePlayback, viewModel.canToggleLoop else {
                return false
            }
            viewModel.toggleLoopEnabled()
            return true

        case .clearLoopPoints:
            guard viewModel.inputMode == .filePlayback, viewModel.hasAnyLoopPoint else {
                return false
            }
            viewModel.clearLoopPoints()
            return true

        case .stepPlaybackRate(let delta):
            guard viewModel.inputMode == .filePlayback else {
                return false
            }
            viewModel.stepPlaybackRate(by: delta)
            return true

        case .resetPlaybackRate:
            guard viewModel.inputMode == .filePlayback, !viewModel.isPlaybackRateDefault else {
                return false
            }
            viewModel.resetPlaybackRate()
            return true

        case .toggleInputMonitorMute:
            viewModel.inputMonitor.toggleMuted()
            return true

        case .applyPresetSlot(let slot):
            return viewModel.applyPreset(atShortcutSlot: slot)

        case .openAudioFile:
            if let onOpenAudioFile {
                onOpenAudioFile()
            } else {
                viewModel.filePlaybackUIState.isImporterPresented = true
            }
            return true
        }
    }

    private static func normalizedSingleCharacter(key: KeyEquivalent, characters: String) -> String {
        if !characters.isEmpty {
            return characters.lowercased()
        }
        return String(key.character).lowercased()
    }
}

/// Availability snapshot for menu bar commands registered in `PhaslitAppCommands`.
struct PhaslitCommandAvailability: Equatable, Sendable {
    let canToggleFilePlayback: Bool
    let canReturnToStart: Bool
    let canSeekFile: Bool
    let canDecreasePlaybackRate: Bool
    let canIncreasePlaybackRate: Bool
    let canResetPlaybackRate: Bool
    let canSetLoopPoints: Bool
    let canToggleLoop: Bool
    let canClearLoopPoints: Bool
    let presetShortcutSlotByID: [String: Int]

    @MainActor
    init(viewModel: PhaslitViewModel) {
        let isFileMode = viewModel.inputMode == .filePlayback
        let hasFile = isFileMode && viewModel.hasLoadedAudioFile

        self.canToggleFilePlayback = hasFile
        self.canReturnToStart = hasFile
        self.canSeekFile = hasFile
        self.canDecreasePlaybackRate =
            isFileMode && viewModel.playbackRate > PhaslitViewModel.playbackSpeedMinRate + 1e-4
        self.canIncreasePlaybackRate =
            isFileMode && viewModel.playbackRate < PhaslitViewModel.playbackSpeedMaxRate - 1e-4
        self.canResetPlaybackRate = isFileMode && !viewModel.isPlaybackRateDefault
        self.canSetLoopPoints = hasFile
        self.canToggleLoop = isFileMode && viewModel.canToggleLoop
        self.canClearLoopPoints = isFileMode && viewModel.hasAnyLoopPoint
        self.presetShortcutSlotByID = Self.presetShortcutSlots(for: viewModel.shortcutPresets)
    }

    static func presetShortcutSlots(for shortcutPresets: [SpatialPreset]) -> [String: Int] {
        var mapping: [String: Int] = [:]
        for (offset, preset) in shortcutPresets.prefix(9).enumerated() {
            mapping[preset.id] = offset + 1
        }
        return mapping
    }
}

/// Application menu bar commands exposing modifier-key shortcuts and transport/preset discovery
/// (`docs/design.md` Section 6.3).
///
/// Only modifier-key shortcuts are registered in `.commands` so text fields are never hijacked;
/// unmodified single-key shortcuts are handled by `MainWindowKeyHandler` via `onKeyPress`.
struct PhaslitAppCommands: Commands {
    @Bindable var viewModel: PhaslitViewModel
    let onOpenAudioFile: @MainActor () -> Void

    var body: some Commands {
        let availability = PhaslitCommandAvailability(viewModel: viewModel)

        CommandGroup(replacing: .appInfo) {
            Button(PhaslitL10n.string("menu.app.about")) {
                AboutPanelConfiguration.showStandardAboutPanel()
            }
            Divider()
            Button(PhaslitL10n.string("menu.app.checkForUpdates")) {
                viewModel.checkForUpdates(isUserInitiated: true)
            }
            .disabled(viewModel.isCheckingForUpdates)
            if let update = viewModel.availableUpdate {
                Button(PhaslitL10n.format("menu.app.openAvailableUpdate", update.tagName)) {
                    viewModel.openAvailableUpdateReleasePage()
                }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button(PhaslitL10n.string("menu.file.openAudio")) {
                _ = MainWindowKeyHandler.perform(
                    .openAudioFile,
                    viewModel: viewModel,
                    onOpenAudioFile: onOpenAudioFile
                )
            }
            .keyboardShortcut("o", modifiers: .command)
        }

        CommandMenu(PhaslitL10n.string("menu.controls.title")) {
            switch viewModel.inputMode {
            case .liveCapture:
                Button(PhaslitL10n.string(viewModel.isActive ? "menu.controls.stop" : "menu.controls.start")) {
                    _ = MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel)
                }
            case .filePlayback:
                Button(PhaslitL10n.string(viewModel.isFilePlaying ? "menu.controls.pause" : "menu.controls.play")) {
                    _ = MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel)
                }
                .disabled(!availability.canToggleFilePlayback)

                Button(PhaslitL10n.string("transport.returnToStart")) {
                    viewModel.returnToStart()
                }
                .disabled(!availability.canReturnToStart)
            }

            Divider()

            Toggle(PhaslitL10n.string("menu.controls.bypass"), isOn: $viewModel.bypass)
                .keyboardShortcut("b", modifiers: .command)

            Toggle(PhaslitL10n.string("menu.controls.muteInputMonitor"), isOn: inputMonitorMutedBinding)
                .keyboardShortcut("m", modifiers: [.command, .shift])

            Divider()

            Menu(PhaslitL10n.string("menu.controls.seek.title")) {
                Button(PhaslitL10n.string("menu.controls.seek.back5s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: -MainWindowKeyHandler.defaultSeekStep),
                        viewModel: viewModel
                    )
                }
                Button(PhaslitL10n.string("menu.controls.seek.forward5s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: MainWindowKeyHandler.defaultSeekStep),
                        viewModel: viewModel
                    )
                }
                Divider()
                Button(PhaslitL10n.string("menu.controls.seek.back15s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: -MainWindowKeyHandler.largeSeekStep),
                        viewModel: viewModel
                    )
                }
                Button(PhaslitL10n.string("menu.controls.seek.forward15s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: MainWindowKeyHandler.largeSeekStep),
                        viewModel: viewModel
                    )
                }
                Divider()
                Button(PhaslitL10n.string("menu.controls.seek.back1s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: -MainWindowKeyHandler.fineSeekStep),
                        viewModel: viewModel
                    )
                }
                Button(PhaslitL10n.string("menu.controls.seek.forward1s")) {
                    _ = MainWindowKeyHandler.perform(
                        .seekFile(delta: MainWindowKeyHandler.fineSeekStep),
                        viewModel: viewModel
                    )
                }
            }
            .disabled(!availability.canSeekFile)

            Divider()

            Button(PhaslitL10n.string("menu.controls.speed.increase")) {
                _ = MainWindowKeyHandler.perform(
                    .stepPlaybackRate(delta: PhaslitViewModel.playbackSpeedStep),
                    viewModel: viewModel
                )
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(!availability.canIncreasePlaybackRate)

            Button(PhaslitL10n.string("menu.controls.speed.decrease")) {
                _ = MainWindowKeyHandler.perform(
                    .stepPlaybackRate(delta: -PhaslitViewModel.playbackSpeedStep),
                    viewModel: viewModel
                )
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(!availability.canDecreasePlaybackRate)

            Button(PhaslitL10n.string("menu.controls.speed.reset")) {
                _ = MainWindowKeyHandler.perform(.resetPlaybackRate, viewModel: viewModel)
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(!availability.canResetPlaybackRate)

            Divider()

            Button(PhaslitL10n.string("menu.controls.loop.setA")) {
                _ = MainWindowKeyHandler.perform(.setLoopPointA, viewModel: viewModel)
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!availability.canSetLoopPoints)

            Button(PhaslitL10n.string("menu.controls.loop.setB")) {
                _ = MainWindowKeyHandler.perform(.setLoopPointB, viewModel: viewModel)
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!availability.canSetLoopPoints)

            Toggle(PhaslitL10n.string("filePlayback.loop.title"), isOn: loopEnabledBinding)
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!availability.canToggleLoop)

            Button(PhaslitL10n.string("menu.controls.loop.clear")) {
                _ = MainWindowKeyHandler.perform(.clearLoopPoints, viewModel: viewModel)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!availability.canClearLoopPoints)
        }

        CommandMenu(PhaslitL10n.string("preset.title")) {
            Section(PhaslitL10n.string("preset.section.builtIn")) {
                ForEach(viewModel.builtInPresets) { preset in
                    presetMenuItem(
                        preset,
                        shortcutSlot: availability.presetShortcutSlotByID[preset.id]
                    )
                }
            }

            if !viewModel.userPresets.isEmpty {
                Divider()
                Section(PhaslitL10n.string("preset.section.user")) {
                    ForEach(viewModel.userPresets) { preset in
                        presetMenuItem(
                            preset,
                            shortcutSlot: availability.presetShortcutSlotByID[preset.id]
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func presetMenuItem(_ preset: SpatialPreset, shortcutSlot: Int?) -> some View {
        let toggle = Toggle(isOn: presetToggleBinding(for: preset)) {
            Text(preset.name)
        }
        if let shortcutSlot, (1...9).contains(shortcutSlot) {
            toggle.keyboardShortcut(KeyEquivalent(Character("\(shortcutSlot)")), modifiers: .command)
        } else {
            toggle
        }
    }

    private var inputMonitorMutedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.inputMonitor.isMuted },
            set: { viewModel.inputMonitor.setMuted($0) }
        )
    }

    private var loopEnabledBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isLoopEnabled },
            set: { viewModel.setLoopEnabled($0) }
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
