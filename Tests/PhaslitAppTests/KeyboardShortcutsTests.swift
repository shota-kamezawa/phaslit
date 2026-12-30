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

    // Immutable SwiftUI key/modifier value types lack Sendable conformance; this suite runs serialized on MainActor.
    struct SingleKeyShortcutCase: @unchecked Sendable, CustomTestStringConvertible {
        let label: String
        let key: KeyEquivalent
        let characters: String
        let modifiers: EventModifiers
        let phase: KeyPress.Phases
        let expected: KeyboardShortcutAction?

        var testDescription: String { label }
    }

    @Test(
        "Resolves single-key shortcuts with modifier filtering and repeat rules",
        arguments: [
            // Space: down fires, repeat ignored, modifiers ignored.
            SingleKeyShortcutCase(
                label: "Space down -> togglePrimaryTransport",
                key: .space,
                characters: " ",
                modifiers: [],
                phase: .down,
                expected: .togglePrimaryTransport
            ),
            SingleKeyShortcutCase(
                label: "Space repeat -> nil",
                key: .space,
                characters: " ",
                modifiers: [],
                phase: .repeat,
                expected: nil
            ),
            SingleKeyShortcutCase(
                label: "Cmd+Space -> nil",
                key: .space,
                characters: " ",
                modifiers: [.command],
                phase: .down,
                expected: nil
            ),
            // Single-letter shortcuts (case-insensitive, Caps Lock tolerated, command/shift/option/control rejected).
            SingleKeyShortcutCase(
                label: "CapsLock+B -> toggleBypass",
                key: KeyEquivalent("b"),
                characters: "B",
                modifiers: [.capsLock],
                phase: .down,
                expected: .toggleBypass
            ),
            SingleKeyShortcutCase(
                label: "Cmd+B -> nil",
                key: KeyEquivalent("b"),
                characters: "b",
                modifiers: [.command],
                phase: .down,
                expected: nil
            ),
            SingleKeyShortcutCase(
                label: "I -> setLoopPointA",
                key: KeyEquivalent("i"),
                characters: "i",
                modifiers: [],
                phase: .down,
                expected: .setLoopPointA
            ),
            SingleKeyShortcutCase(
                label: "O -> setLoopPointB",
                key: KeyEquivalent("o"),
                characters: "o",
                modifiers: [],
                phase: .down,
                expected: .setLoopPointB
            ),
            SingleKeyShortcutCase(
                label: "L -> toggleLoopEnabled",
                key: KeyEquivalent("l"),
                characters: "l",
                modifiers: [],
                phase: .down,
                expected: .toggleLoopEnabled
            ),
            SingleKeyShortcutCase(
                label: "M -> toggleInputMonitorMute",
                key: KeyEquivalent("m"),
                characters: "m",
                modifiers: [],
                phase: .down,
                expected: .toggleInputMonitorMute
            ),
            // Arrow seek shortcuts: default (5s), shift (15s), option (1s), supporting key repeat.
            SingleKeyShortcutCase(
                label: "Left -> seek -5s",
                key: .leftArrow,
                characters: "",
                modifiers: [],
                phase: .down,
                expected: .seekFile(delta: -5.0)
            ),
            SingleKeyShortcutCase(
                label: "Right repeat -> seek +5s",
                key: .rightArrow,
                characters: "",
                modifiers: [],
                phase: .repeat,
                expected: .seekFile(delta: 5.0)
            ),
            SingleKeyShortcutCase(
                label: "Shift+Left -> seek -15s",
                key: .leftArrow,
                characters: "",
                modifiers: [.shift],
                phase: .down,
                expected: .seekFile(delta: -15.0)
            ),
            SingleKeyShortcutCase(
                label: "Shift+Right -> seek +15s",
                key: .rightArrow,
                characters: "",
                modifiers: [.shift],
                phase: .down,
                expected: .seekFile(delta: 15.0)
            ),
            SingleKeyShortcutCase(
                label: "Option+Left -> seek -1s",
                key: .leftArrow,
                characters: "",
                modifiers: [.option],
                phase: .down,
                expected: .seekFile(delta: -1.0)
            ),
            SingleKeyShortcutCase(
                label: "Option+Right -> seek +1s",
                key: .rightArrow,
                characters: "",
                modifiers: [.option],
                phase: .down,
                expected: .seekFile(delta: 1.0)
            ),
            SingleKeyShortcutCase(
                label: "Cmd+Right -> nil",
                key: .rightArrow,
                characters: "",
                modifiers: [.command],
                phase: .down,
                expected: nil
            ),
            SingleKeyShortcutCase(
                label: "Shift+Option+Right -> nil",
                key: .rightArrow,
                characters: "",
                modifiers: [.shift, .option],
                phase: .down,
                expected: nil
            ),
        ]
    )
    func resolvesSingleKeyShortcuts(testCase: SingleKeyShortcutCase) {
        // When
        let actual = MainWindowKeyHandler.resolveSingleKeyAction(
            key: testCase.key,
            characters: testCase.characters,
            modifiers: testCase.modifiers,
            phase: testCase.phase,
            focusContext: .none
        )

        // Then
        #expect(actual == testCase.expected)
    }

    // Immutable SwiftUI key/modifier value types lack Sendable conformance; this suite runs serialized on MainActor.
    struct FocusGuardCase: @unchecked Sendable, CustomTestStringConvertible {
        let label: String
        let focusContext: KeyboardShortcutFocusContext
        let key: KeyEquivalent
        let characters: String
        let expected: KeyboardShortcutAction?

        var testDescription: String { label }
    }

    nonisolated private static let textFocusedContext = KeyboardShortcutFocusContext(
        isTextInputFocused: true,
        isInteractiveControlFocused: true,
        isDirectionalControlFocused: true,
        isModalOrPopoverPresented: false
    )

    nonisolated private static let modalPresentedContext = KeyboardShortcutFocusContext(
        isTextInputFocused: false,
        isInteractiveControlFocused: false,
        isDirectionalControlFocused: false,
        isModalOrPopoverPresented: true
    )

    nonisolated private static let controlFocusedContext = KeyboardShortcutFocusContext(
        isTextInputFocused: false,
        isInteractiveControlFocused: true,
        isDirectionalControlFocused: true,
        isModalOrPopoverPresented: false
    )

    @Test(
        "Guards single-key shortcuts during text input, modal/popover presentation, and focused controls",
        arguments: [
            // Text input blocks every single-key shortcut.
            FocusGuardCase(
                label: "textFocused blocks Space", focusContext: textFocusedContext, key: .space, characters: " ",
                expected: nil),
            FocusGuardCase(
                label: "textFocused blocks B", focusContext: textFocusedContext, key: KeyEquivalent("b"),
                characters: "b", expected: nil),
            FocusGuardCase(
                label: "textFocused blocks Right", focusContext: textFocusedContext, key: .rightArrow, characters: "",
                expected: nil),
            FocusGuardCase(
                label: "textFocused blocks M", focusContext: textFocusedContext, key: KeyEquivalent("m"),
                characters: "m", expected: nil),
            // Modal/popover presentation blocks every single-key shortcut.
            FocusGuardCase(
                label: "modalPresented blocks Space", focusContext: modalPresentedContext, key: .space, characters: " ",
                expected: nil),
            FocusGuardCase(
                label: "modalPresented blocks B", focusContext: modalPresentedContext, key: KeyEquivalent("b"),
                characters: "b", expected: nil),
            FocusGuardCase(
                label: "modalPresented blocks Right", focusContext: modalPresentedContext, key: .rightArrow,
                characters: "", expected: nil),
            FocusGuardCase(
                label: "modalPresented blocks M", focusContext: modalPresentedContext, key: KeyEquivalent("m"),
                characters: "m", expected: nil),
            // Focused interactive/directional controls block Space and arrows, while still allowing B/M.
            FocusGuardCase(
                label: "controlFocused blocks Space", focusContext: controlFocusedContext, key: .space, characters: " ",
                expected: nil),
            FocusGuardCase(
                label: "controlFocused blocks Left", focusContext: controlFocusedContext, key: .leftArrow,
                characters: "", expected: nil),
            FocusGuardCase(
                label: "controlFocused allows B", focusContext: controlFocusedContext, key: KeyEquivalent("b"),
                characters: "b", expected: .toggleBypass),
            FocusGuardCase(
                label: "controlFocused allows M", focusContext: controlFocusedContext, key: KeyEquivalent("m"),
                characters: "m", expected: .toggleInputMonitorMute),
        ]
    )
    func guardsSingleKeyShortcutsByFocusContext(testCase: FocusGuardCase) {
        // When
        let actual = MainWindowKeyHandler.resolveSingleKeyAction(
            key: testCase.key,
            characters: testCase.characters,
            modifiers: [],
            phase: .down,
            focusContext: testCase.focusContext
        )

        // Then
        #expect(actual == testCase.expected)
    }

    enum ResponderKind: String, Sendable {
        case textView
        case editableTextField
        case staticLabel
        case slider
        case button
        case tableView
        case collectionView
        case plainView

        @MainActor
        func makeResponder() -> NSResponder {
            switch self {
            case .textView:
                return NSTextView()
            case .editableTextField:
                let field = NSTextField()
                field.isEditable = true
                return field
            case .staticLabel:
                let label = NSTextField(labelWithString: "Readonly")
                label.isEditable = false
                label.isSelectable = false
                return label
            case .slider:
                return NSSlider()
            case .button:
                return NSButton()
            case .tableView:
                return NSTableView()
            case .collectionView:
                return NSCollectionView()
            case .plainView:
                return NSView()
            }
        }
    }

    struct ResponderInspectionCase: Sendable, CustomTestStringConvertible {
        let kind: ResponderKind
        let isTextInput: Bool
        let isInteractiveControl: Bool
        let isDirectionalControl: Bool

        var testDescription: String { kind.rawValue }
    }

    @Test(
        "Inspects AppKit responders accurately for focus guard classification",
        arguments: [
            ResponderInspectionCase(
                kind: .textView, isTextInput: true, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .editableTextField, isTextInput: true, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .staticLabel, isTextInput: false, isInteractiveControl: false, isDirectionalControl: false),
            ResponderInspectionCase(
                kind: .slider, isTextInput: false, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .button, isTextInput: false, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .tableView, isTextInput: false, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .collectionView, isTextInput: false, isInteractiveControl: true, isDirectionalControl: true),
            ResponderInspectionCase(
                kind: .plainView, isTextInput: false, isInteractiveControl: false, isDirectionalControl: false),
        ]
    )
    func inspectsAppKitResponders(testCase: ResponderInspectionCase) {
        // Given
        let responder = testCase.kind.makeResponder()

        // When
        let flags = KeyboardShortcutFocusContext.inspectResponder(responder)

        // Then
        #expect(flags.isTextInput == testCase.isTextInput)
        #expect(flags.isInteractiveControl == testCase.isInteractiveControl)
        #expect(flags.isDirectionalControl == testCase.isDirectionalControl)
    }

    @Test("Inspects SwiftUI modal and popover states accurately for focus guards")
    func inspectsModalAndPopoverStates() {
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
