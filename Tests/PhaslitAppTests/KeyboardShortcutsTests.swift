import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import SwiftUI
import Testing

@testable import PhaslitApp

@Suite("Keyboard Shortcuts and App Commands Tests", .serialized)
@MainActor
struct KeyboardShortcutsTests {
    private static func makeHarness() -> (
        viewModel: PhaslitViewModel,
        uiState: MainWindowUIState,
        liveBackend: ShortcutTestLiveBackend,
        fileBackend: ShortcutTestFileBackend
    ) {
        let liveBackend = ShortcutTestLiveBackend()
        let fileBackend = ShortcutTestFileBackend()
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: liveBackend),
            fileEngine: AudioFilePlaybackEngine(backend: fileBackend),
            parameterStore: SpatialParameterStore(),
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        let uiState = MainWindowUIState()
        return (viewModel, uiState, liveBackend, fileBackend)
    }

    @Test("Resolves single-key shortcuts with modifier filtering and repeat rules")
    func resolvesSingleKeyShortcuts() {
        // Space: down fires, repeat ignored, modifiers ignored.
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .space,
                characters: " ",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .togglePrimaryTransport
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .space,
                characters: " ",
                modifiers: [],
                phase: .repeat,
                focusContext: .none
            ) == nil
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .space,
                characters: " ",
                modifiers: [.command],
                phase: .down,
                focusContext: .none
            ) == nil
        )

        // Single-letter shortcuts (case-insensitive, Caps Lock tolerated, command/shift/option/control rejected).
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("b"),
                characters: "B",
                modifiers: [.capsLock],
                phase: .down,
                focusContext: .none
            ) == .toggleBypass
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("b"),
                characters: "b",
                modifiers: [.command],
                phase: .down,
                focusContext: .none
            ) == nil
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("i"),
                characters: "i",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .setLoopPointA
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("o"),
                characters: "o",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .setLoopPointB
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("l"),
                characters: "l",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .toggleLoopEnabled
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("m"),
                characters: "m",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .toggleInputMonitorMute
        )

        // Arrow seek shortcuts: default (5s), shift (15s), option (1s), supporting key repeat.
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .leftArrow,
                characters: "",
                modifiers: [],
                phase: .down,
                focusContext: .none
            ) == .seekFile(delta: -5.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .rightArrow,
                characters: "",
                modifiers: [],
                phase: .repeat,
                focusContext: .none
            ) == .seekFile(delta: 5.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .leftArrow,
                characters: "",
                modifiers: [.shift],
                phase: .down,
                focusContext: .none
            ) == .seekFile(delta: -15.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .rightArrow,
                characters: "",
                modifiers: [.shift],
                phase: .down,
                focusContext: .none
            ) == .seekFile(delta: 15.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .leftArrow,
                characters: "",
                modifiers: [.option],
                phase: .down,
                focusContext: .none
            ) == .seekFile(delta: -1.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .rightArrow,
                characters: "",
                modifiers: [.option],
                phase: .down,
                focusContext: .none
            ) == .seekFile(delta: 1.0)
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .rightArrow,
                characters: "",
                modifiers: [.command],
                phase: .down,
                focusContext: .none
            ) == nil
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .rightArrow,
                characters: "",
                modifiers: [.shift, .option],
                phase: .down,
                focusContext: .none
            ) == nil
        )
    }

    @Test("Guards single-key shortcuts during text input, modal/popover presentation, and focused controls")
    func guardsSingleKeyShortcutsByFocusContext() {
        let textFocused = KeyboardShortcutFocusContext(
            isTextInputFocused: true,
            isInteractiveControlFocused: true,
            isDirectionalControlFocused: true,
            isModalOrPopoverPresented: false
        )
        let modalPresented = KeyboardShortcutFocusContext(
            isTextInputFocused: false,
            isInteractiveControlFocused: false,
            isDirectionalControlFocused: false,
            isModalOrPopoverPresented: true
        )
        let controlFocused = KeyboardShortcutFocusContext(
            isTextInputFocused: false,
            isInteractiveControlFocused: true,
            isDirectionalControlFocused: true,
            isModalOrPopoverPresented: false
        )

        // Text input and modals block every single-key shortcut.
        for context in [textFocused, modalPresented] {
            #expect(
                MainWindowKeyHandler.resolveSingleKeyAction(
                    key: .space, characters: " ", modifiers: [], phase: .down, focusContext: context
                ) == nil
            )
            #expect(
                MainWindowKeyHandler.resolveSingleKeyAction(
                    key: KeyEquivalent("b"), characters: "b", modifiers: [], phase: .down, focusContext: context
                ) == nil
            )
            #expect(
                MainWindowKeyHandler.resolveSingleKeyAction(
                    key: .rightArrow, characters: "", modifiers: [], phase: .down, focusContext: context
                ) == nil
            )
            #expect(
                MainWindowKeyHandler.resolveSingleKeyAction(
                    key: KeyEquivalent("m"), characters: "m", modifiers: [], phase: .down, focusContext: context
                ) == nil
            )
        }

        // Focused interactive/directional controls block Space and arrows, while still allowing B/M/I/O/L.
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .space, characters: " ", modifiers: [], phase: .down, focusContext: controlFocused
            ) == nil
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: .leftArrow, characters: "", modifiers: [], phase: .down, focusContext: controlFocused
            ) == nil
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("b"), characters: "b", modifiers: [], phase: .down, focusContext: controlFocused
            ) == .toggleBypass
        )
        #expect(
            MainWindowKeyHandler.resolveSingleKeyAction(
                key: KeyEquivalent("m"), characters: "m", modifiers: [], phase: .down, focusContext: controlFocused
            ) == .toggleInputMonitorMute
        )
    }

    @Test("Inspects AppKit responders and SwiftUI modal/popover states accurately for focus guards")
    func inspectsRespondersAndModalStates() {
        let textViewFlags = KeyboardShortcutFocusContext.inspectResponder(NSTextView())
        #expect(textViewFlags.isTextInput)
        #expect(textViewFlags.isInteractiveControl)
        #expect(textViewFlags.isDirectionalControl)

        let editableField = NSTextField()
        editableField.isEditable = true
        let editableFieldFlags = KeyboardShortcutFocusContext.inspectResponder(editableField)
        #expect(editableFieldFlags.isTextInput)

        let staticLabel = NSTextField(labelWithString: "Readonly")
        staticLabel.isEditable = false
        staticLabel.isSelectable = false
        let staticLabelFlags = KeyboardShortcutFocusContext.inspectResponder(staticLabel)
        #expect(!staticLabelFlags.isTextInput)

        let sliderFlags = KeyboardShortcutFocusContext.inspectResponder(NSSlider())
        #expect(!sliderFlags.isTextInput)
        #expect(sliderFlags.isInteractiveControl)
        #expect(sliderFlags.isDirectionalControl)

        let buttonFlags = KeyboardShortcutFocusContext.inspectResponder(NSButton())
        #expect(!buttonFlags.isTextInput)
        #expect(buttonFlags.isInteractiveControl)

        let tableViewFlags = KeyboardShortcutFocusContext.inspectResponder(NSTableView())
        #expect(!tableViewFlags.isTextInput)
        #expect(tableViewFlags.isInteractiveControl)
        #expect(tableViewFlags.isDirectionalControl)

        let collectionViewFlags = KeyboardShortcutFocusContext.inspectResponder(NSCollectionView())
        #expect(!collectionViewFlags.isTextInput)
        #expect(collectionViewFlags.isInteractiveControl)
        #expect(collectionViewFlags.isDirectionalControl)

        let plainViewFlags = KeyboardShortcutFocusContext.inspectResponder(NSView())
        #expect(!plainViewFlags.isTextInput)
        #expect(!plainViewFlags.isInteractiveControl)
        #expect(!plainViewFlags.isDirectionalControl)

        let (viewModel, uiState, _, _) = Self.makeHarness()
        defer { viewModel.shutdown() }

        #expect(
            !KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)

        #expect(
            KeyboardShortcutFocusContext.current(
                viewModel: viewModel,
                uiState: uiState,
                window: nil,
                hasModalWindow: true
            ).isModalOrPopoverPresented
        )

        viewModel.presetUIState.presentSaveNew()
        #expect(
            KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)
        viewModel.presetUIState.dismissActiveSheet()

        viewModel.filePlaybackUIState.isImporterPresented = true
        #expect(
            KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)
        viewModel.filePlaybackUIState.isImporterPresented = false

        uiState.noticeOverlayState.isErrorDetailPresented = true
        #expect(
            KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)
        uiState.noticeOverlayState.isErrorDetailPresented = false

        viewModel.latencyUIState.isBreakdownPresented = true
        #expect(
            KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)
        viewModel.latencyUIState.isBreakdownPresented = false

        viewModel.inputMonitor.latencyUIState.isBreakdownPresented = true
        #expect(
            KeyboardShortcutFocusContext.current(viewModel: viewModel, uiState: uiState, window: nil)
                .isModalOrPopoverPresented)
        viewModel.inputMonitor.latencyUIState.isBreakdownPresented = false
    }

    @Test("Executes transport, seek, bypass, A-B loop, input monitor mute, preset, and open-file actions")
    func executesShortcutActionsAcrossModes() throws {
        let (viewModel, _, _, fileBackend) = Self.makeHarness()
        defer { viewModel.shutdown() }

        // 1. Live capture mode: Space starts/stops capture, file-only actions are ignored.
        viewModel.selectInputMode(.liveCapture)
        #expect(!viewModel.isActive)
        #expect(MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel))
        #expect(viewModel.isActive)
        #expect(MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel))
        #expect(!viewModel.isActive)

        #expect(!MainWindowKeyHandler.perform(.seekFile(delta: 5.0), viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.setLoopPointA, viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.setLoopPointB, viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.toggleLoopEnabled, viewModel: viewModel))
        #expect(
            !MainWindowKeyHandler.perform(
                .stepPlaybackRate(delta: PhaslitViewModel.playbackSpeedStep),
                viewModel: viewModel
            )
        )
        #expect(!MainWindowKeyHandler.perform(.resetPlaybackRate, viewModel: viewModel))

        // Bypass and input monitor mute work in live capture mode.
        #expect(!viewModel.bypass)
        #expect(MainWindowKeyHandler.perform(.toggleBypass, viewModel: viewModel))
        #expect(viewModel.bypass)
        #expect(MainWindowKeyHandler.perform(.toggleBypass, viewModel: viewModel))
        #expect(!viewModel.bypass)

        #expect(!viewModel.inputMonitor.isMuted)
        #expect(MainWindowKeyHandler.perform(.toggleInputMonitorMute, viewModel: viewModel))
        #expect(viewModel.inputMonitor.isMuted)
        #expect(MainWindowKeyHandler.perform(.toggleInputMonitorMute, viewModel: viewModel))
        #expect(!viewModel.inputMonitor.isMuted)

        // Open audio file action triggers importer without leaving live capture until a file is chosen.
        var openFileCallbackCount = 0
        #expect(
            MainWindowKeyHandler.perform(.openAudioFile, viewModel: viewModel) {
                openFileCallbackCount += 1
            }
        )
        #expect(openFileCallbackCount == 1)
        #expect(viewModel.inputMode == .liveCapture)

        // 2. File playback mode without loaded file: Space and seek are ignored.
        viewModel.selectInputMode(.filePlayback)
        #expect(!MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.seekFile(delta: 5.0), viewModel: viewModel))

        // Load a 120-second file and test transport, seek, and A-B loop shortcuts.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/shortcut-test.wav"))
        #expect(viewModel.hasLoadedAudioFile)
        #expect(MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel))
        #expect(viewModel.isFilePlaying)
        #expect(MainWindowKeyHandler.perform(.togglePrimaryTransport, viewModel: viewModel))
        #expect(!viewModel.isFilePlaying)

        // Seek relative: +5s, +15s, -1s, clamp at 0 and duration.
        fileBackend.setCurrentTime(10.0)
        viewModel.seekFile(to: 10.0)
        #expect(MainWindowKeyHandler.perform(.seekFile(delta: 5.0), viewModel: viewModel))
        #expect(abs(viewModel.playbackCurrentTime - 15.0) < 1e-6)
        #expect(MainWindowKeyHandler.perform(.seekFile(delta: 15.0), viewModel: viewModel))
        #expect(abs(viewModel.playbackCurrentTime - 30.0) < 1e-6)
        #expect(MainWindowKeyHandler.perform(.seekFile(delta: -1.0), viewModel: viewModel))
        #expect(abs(viewModel.playbackCurrentTime - 29.0) < 1e-6)
        #expect(MainWindowKeyHandler.perform(.seekFile(delta: -100.0), viewModel: viewModel))
        #expect(abs(viewModel.playbackCurrentTime - 0.0) < 1e-6)

        // A-B loop via I / O / L / Shift+Cmd+L.
        viewModel.seekFile(to: 10.0)
        #expect(MainWindowKeyHandler.perform(.setLoopPointA, viewModel: viewModel))
        #expect(viewModel.loopPointA == 10.0)
        viewModel.seekFile(to: 25.0)
        #expect(MainWindowKeyHandler.perform(.setLoopPointB, viewModel: viewModel))
        #expect(viewModel.loopPointB == 25.0)
        #expect(viewModel.isLoopEnabled)
        #expect(MainWindowKeyHandler.perform(.toggleLoopEnabled, viewModel: viewModel))
        #expect(!viewModel.isLoopEnabled)
        #expect(MainWindowKeyHandler.perform(.toggleLoopEnabled, viewModel: viewModel))
        #expect(viewModel.isLoopEnabled)
        #expect(MainWindowKeyHandler.perform(.clearLoopPoints, viewModel: viewModel))
        #expect(!viewModel.hasAnyLoopPoint)

        // Playback rate step and reset in file mode.
        #expect(!MainWindowKeyHandler.perform(.resetPlaybackRate, viewModel: viewModel))
        #expect(
            MainWindowKeyHandler.perform(
                .stepPlaybackRate(delta: PhaslitViewModel.playbackSpeedStep),
                viewModel: viewModel
            )
        )
        #expect(abs(viewModel.playbackRate - (1.0 + PhaslitViewModel.playbackSpeedStep)) < 1e-4)
        #expect(MainWindowKeyHandler.perform(.resetPlaybackRate, viewModel: viewModel))
        #expect(viewModel.isPlaybackRateDefault)

        // 3. Preset slots ⌘1...⌘9 map built-in presets followed by user presets.
        let builtInCount = viewModel.builtInPresets.count
        #expect(builtInCount >= 2)
        #expect(MainWindowKeyHandler.perform(.applyPresetSlot(1), viewModel: viewModel))
        #expect(viewModel.selectedPresetID == viewModel.builtInPresets[0].id)

        let userPreset = try viewModel.saveCurrentAsPreset(name: "Custom Slot")
        let userSlot = builtInCount + 1
        #expect(userSlot <= 9)
        #expect(MainWindowKeyHandler.perform(.applyPresetSlot(userSlot), viewModel: viewModel))
        #expect(viewModel.selectedPresetID == userPreset.id)
        #expect(!MainWindowKeyHandler.perform(.applyPresetSlot(0), viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.applyPresetSlot(10), viewModel: viewModel))
        #expect(!MainWindowKeyHandler.perform(.applyPresetSlot(userSlot + 1), viewModel: viewModel))
    }

    @Test("PhaslitCommandAvailability computes menu item enabled states and caps preset shortcuts at 9")
    func commandAvailabilityAndPresetSlots() throws {
        let (viewModel, _, _, _) = Self.makeHarness()
        defer { viewModel.shutdown() }

        // In live mode, file playback commands are disabled.
        viewModel.selectInputMode(.liveCapture)
        let liveAvailability = PhaslitCommandAvailability(viewModel: viewModel)
        #expect(!liveAvailability.canToggleFilePlayback)
        #expect(!liveAvailability.canReturnToStart)
        #expect(!liveAvailability.canSeekFile)
        #expect(!liveAvailability.canDecreasePlaybackRate)
        #expect(!liveAvailability.canIncreasePlaybackRate)
        #expect(!liveAvailability.canResetPlaybackRate)
        #expect(!liveAvailability.canSetLoopPoints)
        #expect(!liveAvailability.canToggleLoop)
        #expect(!liveAvailability.canClearLoopPoints)

        // In file mode with a loaded file and custom rate/loop points, commands enable appropriately.
        viewModel.loadAudioFile(at: URL(fileURLWithPath: "/tmp/menu-test.wav"))
        viewModel.setPlaybackRate(1.25)
        viewModel.setLoopPointA(at: 5.0)
        viewModel.setLoopPointB(at: 15.0)
        let fileAvailability = PhaslitCommandAvailability(viewModel: viewModel)
        #expect(fileAvailability.canToggleFilePlayback)
        #expect(fileAvailability.canReturnToStart)
        #expect(fileAvailability.canSeekFile)
        #expect(fileAvailability.canDecreasePlaybackRate)
        #expect(fileAvailability.canIncreasePlaybackRate)
        #expect(fileAvailability.canResetPlaybackRate)
        #expect(fileAvailability.canSetLoopPoints)
        #expect(fileAvailability.canToggleLoop)
        #expect(fileAvailability.canClearLoopPoints)

        // Min/max playback rate boundaries disable the corresponding step command.
        viewModel.setPlaybackRate(PhaslitViewModel.playbackSpeedMinRate)
        let minRateAvailability = PhaslitCommandAvailability(viewModel: viewModel)
        #expect(!minRateAvailability.canDecreasePlaybackRate)
        #expect(minRateAvailability.canIncreasePlaybackRate)
        #expect(minRateAvailability.canResetPlaybackRate)

        viewModel.setPlaybackRate(PhaslitViewModel.playbackSpeedMaxRate)
        let maxRateAvailability = PhaslitCommandAvailability(viewModel: viewModel)
        #expect(maxRateAvailability.canDecreasePlaybackRate)
        #expect(!maxRateAvailability.canIncreasePlaybackRate)
        #expect(maxRateAvailability.canResetPlaybackRate)

        // Add enough user presets to exceed 9 total presets -> only first 9 receive ⌘1...⌘9.
        for index in 1...5 {
            _ = try viewModel.saveCurrentAsPreset(name: "Extra Preset \(index)")
        }
        #expect(viewModel.allPresets.count > 9)
        let cappedAvailability = PhaslitCommandAvailability(viewModel: viewModel)
        #expect(cappedAvailability.presetShortcutSlotByID.count == 9)
        #expect(cappedAvailability.presetShortcutSlotByID[viewModel.allPresets[0].id] == 1)
        #expect(cappedAvailability.presetShortcutSlotByID[viewModel.allPresets[8].id] == 9)
        #expect(cappedAvailability.presetShortcutSlotByID[viewModel.allPresets[9].id] == nil)
    }
}

// MARK: - Test Doubles

private final class ShortcutTestLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 10,
        uid: "shortcut-test-output",
        name: "Studio Monitor",
        sampleRate: 48_000
    )
    var latencyMetrics: LiveCaptureLatencyMetrics? { nil }
    func teardown() {}
}

private final class ShortcutTestLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        ShortcutTestLiveSession()
    }
}

private final class ShortcutTestFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var position: TimeInterval = 0
    private var rate: Float = AudioFilePlaybackSpeed.defaultRate
    private var transpose: PitchTranspose = .zero
    private var activeLoop: AudioFileLoopRange?
    private var eventHandler: (@Sendable (AudioFilePlaybackEvent) -> Void)?

    var state: AudioFilePlaybackState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var currentTime: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return position
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return rate
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return transpose
    }

    var loopRange: AudioFileLoopRange? {
        lock.lock()
        defer { lock.unlock() }
        return activeLoop
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? { nil }

    func setCurrentTime(_ newTime: TimeInterval) {
        lock.lock()
        position = newTime
        lock.unlock()
    }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    func loadFile(at url: URL) throws -> AudioFileMetadata {
        let metadata = AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: 120.0,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 5_760_000,
            formatLabel: "WAV"
        )
        lock.lock()
        position = 0
        currentState = .stopped(file: metadata)
        let handler = eventHandler
        lock.unlock()
        handler?(.stateChanged(.stopped(file: metadata)))
        return metadata
    }

    func play() throws {
        guard let file = state.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        let device = AudioOutputDevice(id: 20, uid: "shortcut-file-out", name: "Speakers", sampleRate: 48_000)
        setState(.playing(file: file, outputDevice: device))
    }

    func pause() {
        if case .playing(let file, _) = state {
            setState(.paused(file: file))
        }
    }

    func stop() {
        if let file = state.loadedFile {
            setState(.stopped(file: file))
        }
    }

    func seek(to time: TimeInterval) throws {
        lock.lock()
        position = time
        lock.unlock()
    }

    func setPlaybackRate(_ rate: Float) {
        lock.lock()
        self.rate = AudioFilePlaybackSpeed.clamped(rate)
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        lock.lock()
        self.transpose = PitchTranspose(semitones: transpose.semitones)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        activeLoop = range
        lock.unlock()
    }

    func releasePlaybackResources() {
        stop()
    }

    func unloadFile() {
        setState(.idle)
    }

    private func setState(_ newState: AudioFilePlaybackState) {
        lock.lock()
        currentState = newState
        let handler = eventHandler
        lock.unlock()
        handler?(.stateChanged(newState))
    }
}
