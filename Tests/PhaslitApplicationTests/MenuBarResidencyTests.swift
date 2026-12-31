import AppKit
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitInputMonitor
import PhaslitLiveCapture
import PhaslitLocalization
import Testing

@testable import PhaslitApplication

@Suite("MenuBar Residency and Lifecycle Tests")
@MainActor
struct MenuBarResidencyTests {
    @Test("MenuBarIconPresentation distinguishes all operational statuses with valid SF Symbols")
    func menuBarIconPresentationReflectsStatus() {
        let statuses: [OperationalStatus] = [.stopped, .active, .bypassed, .reconfiguring, .paused]
        let presentations = statuses.map { MenuBarIconPresentation(status: $0) }

        // Every operational status has a distinct symbol and accessibility label.
        #expect(Set(presentations.map(\.systemImageName)).count == statuses.count)
        #expect(Set(presentations.map(\.accessibilityLabel)).count == statuses.count)

        PhaslitL10n.withLanguage(.en) {
            let pausedPresentation = MenuBarIconPresentation(status: .paused)
            #expect(pausedPresentation.systemImageName == "pause.circle")
            #expect(pausedPresentation.accessibilityLabel == "Phaslit: Paused")
            #expect(pausedPresentation.statusSummary == "Paused")
        }
        PhaslitL10n.withLanguage(.ja) {
            let pausedPresentation = MenuBarIconPresentation(status: .paused)
            #expect(pausedPresentation.systemImageName == "pause.circle")
            #expect(pausedPresentation.accessibilityLabel == "Phaslit: 一時停止")
            #expect(pausedPresentation.statusSummary == "一時停止")
        }

        for presentation in presentations {
            #expect(
                NSImage(systemSymbolName: presentation.systemImageName, accessibilityDescription: nil) != nil,
                "Expected valid macOS SF Symbol: \(presentation.systemImageName)"
            )
        }

        // ViewModel icon presentation tracks live capture, bypass, reconfiguring, and stop transitions.
        let viewModel = makeViewModel().viewModel
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .stopped))

        viewModel.start()
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .active))

        viewModel.toggleBypass()
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .bypassed))

        viewModel.handleEngineEvent(
            .stateChanged(.reconfiguring(source: .systemAudio, reason: .defaultOutputDeviceChanged))
        )
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .reconfiguring))

        viewModel.stop()
        #expect(viewModel.menuBarIconPresentation == MenuBarIconPresentation(status: .stopped))
    }

    @Test("AppResidencyPolicy evaluates Dock activation policy and termination across all combinations")
    func residencyPolicyTruthTable() {
        for resident in [false, true] {
            #expect(
                AppResidencyPolicy.shouldTerminateAfterLastWindowClosed(isMenuBarResidentEnabled: resident) == !resident
            )
            for hideDock in [false, true] {
                for windowOpen in [false, true] {
                    let expected: AppActivationPolicy =
                        (resident && hideDock && !windowOpen) ? .accessory : .regular
                    let actual = AppResidencyPolicy.activationPolicy(
                        isMenuBarResidentEnabled: resident,
                        hideDockIconWhenWindowClosed: hideDock,
                        isMainWindowOpen: windowOpen
                    )
                    #expect(actual == expected)
                }
            }
        }
    }

    @Test("Closing the main window terminates and releases active tap when resident mode is disabled")
    func windowCloseTerminatesWhenNonResident() {
        let harness = makeLifecycleHarness(residentEnabled: false, hideDockWhenClosed: true)
        harness.controller.handleApplicationDidFinishLaunching()

        #expect(harness.controller.handleApplicationShouldTerminateAfterLastWindowClosed())
        #expect(harness.appliedPolicies == [.regular])

        harness.viewModel.start()
        #expect(harness.viewModel.isRunning)
        #expect(harness.suddenTermination.disableCount == 1)
        #expect(harness.suddenTermination.enableCount == 0)

        // Closing the main window synchronously shuts down audio capture and requests termination.
        harness.controller.handleMainWindowClosed()
        #expect(!harness.controller.isMainWindowOpen)
        #expect(harness.controller.isTerminating)
        #expect(harness.viewModel.operationalStatus == .stopped)
        #expect(harness.backend.createdSessions.count == 1)
        #expect(harness.backend.createdSessions[0].teardownCount == 1)
        #expect(harness.observerStopCount.value == 1)
        #expect(harness.suddenTermination.enableCount == 1)
        #expect(harness.terminateCount == 1)
    }

    @Test("Resident mode keeps capture running on window close, updates Dock policy, and restores main window")
    func residentModeWindowLifecycleAndDockPolicy() throws {
        let harness = makeLifecycleHarness(residentEnabled: true, hideDockWhenClosed: false)
        harness.controller.handleApplicationDidFinishLaunching()

        harness.viewModel.setVisualizationAttached(true)
        harness.viewModel.start()
        #expect(harness.viewModel.isRunning)
        #expect(harness.viewModel.isSpectrumRenderingActive)
        #expect(!harness.controller.handleApplicationShouldTerminateAfterLastWindowClosed())

        // Closing main window in resident mode keeps audio running and pauses 2D visualization.
        harness.controller.handleMainWindowClosed()
        #expect(!harness.controller.isMainWindowOpen)
        #expect(!harness.controller.isTerminating)
        #expect(harness.terminateCount == 0)
        #expect(harness.viewModel.isRunning)
        #expect(!harness.viewModel.isSpectrumRenderingActive)
        #expect(harness.backend.createdSessions[0].teardownCount == 0)
        #expect(harness.controller.currentActivationPolicy == .regular)

        // Enabling Dock hiding while closed immediately transitions to `.accessory`.
        harness.viewModel.hideDockIconWhenWindowClosed = true
        #expect(harness.controller.currentActivationPolicy == .accessory)
        #expect(harness.appliedPolicies.last == .accessory)

        // Quick controls from the menu bar continue working while backgrounded.
        harness.viewModel.toggleBypass()
        #expect(harness.viewModel.operationalStatus == .bypassed)
        #expect(harness.viewModel.menuBarIconPresentation.systemImageName == "arrow.triangle.branch")

        let vocalCut = try #require(harness.viewModel.builtInPresets.first { $0.name == "Vocal Cut" })
        #expect(harness.viewModel.applyPreset(id: vocalCut.id))
        #expect(harness.viewModel.selectedPresetID == vocalCut.id)
        #expect(harness.viewModel.menuBarPresetLabel == "Vocal Cut")
        #expect(harness.viewModel.bypass)

        // Re-opening the main window restores `.regular` policy before revealing and activating.
        let activateBeforeOpen = harness.activateCount
        harness.controller.openMainWindow()
        #expect(harness.controller.isMainWindowOpen)
        #expect(harness.controller.currentActivationPolicy == .regular)
        #expect(harness.appliedPolicies.last == .regular)
        #expect(harness.revealMainWindowCount == 1)
        #expect(harness.activateCount == activateBeforeOpen + 1)

        // Closing again hides the Dock icon; turning resident mode off while closed restores Dock without force-quitting.
        harness.controller.handleMainWindowClosed()
        #expect(harness.controller.currentActivationPolicy == .accessory)
        harness.viewModel.isMenuBarResidentEnabled = false
        #expect(harness.controller.currentActivationPolicy == .regular)
        #expect(harness.terminateCount == 0)
        #expect(harness.viewModel.isRunning)

        // Reopen via Dock icon brings back the main window; closing it now terminates cleanly.
        #expect(harness.controller.handleApplicationShouldHandleReopen(hasVisibleWindows: false))
        #expect(harness.controller.isMainWindowOpen)
        #expect(harness.revealMainWindowCount == 2)

        harness.controller.handleMainWindowClosed()
        #expect(harness.terminateCount == 1)
        #expect(harness.viewModel.operationalStatus == .stopped)
        #expect(harness.backend.createdSessions[0].teardownCount == 1)
    }

    @Test("Menu bar quit, applicationShouldTerminate, and system power-off safely tear down taps idempotently")
    func quitAndSystemPowerOffTeardownSafety() {
        // 1. Menu bar quit while backgrounded in resident mode.
        let quitHarness = makeLifecycleHarness(residentEnabled: true, hideDockWhenClosed: true)
        quitHarness.controller.handleApplicationDidFinishLaunching()
        quitHarness.viewModel.start()
        quitHarness.controller.handleMainWindowClosed()
        #expect(quitHarness.viewModel.isRunning)

        quitHarness.controller.requestQuit()
        #expect(quitHarness.viewModel.operationalStatus == .stopped)
        #expect(quitHarness.backend.createdSessions[0].teardownCount == 1)
        #expect(quitHarness.observerStopCount.value == 1)
        #expect(quitHarness.suddenTermination.disableCount == 1)
        #expect(quitHarness.suddenTermination.enableCount == 1)
        #expect(quitHarness.terminateCount == 1)

        // Subsequent AppKit termination callbacks and duplicate quit requests are idempotent.
        quitHarness.controller.requestQuit()
        #expect(quitHarness.terminateCount == 1)
        #expect(quitHarness.controller.handleApplicationShouldTerminate() == .terminateNow)
        quitHarness.controller.handleApplicationWillTerminate()
        #expect(quitHarness.backend.createdSessions[0].teardownCount == 1)
        #expect(quitHarness.observerStopCount.value == 1)
        #expect(quitHarness.suddenTermination.enableCount == 1)

        // 2. System shutdown / logout notification while capturing in background.
        let powerOffHarness = makeLifecycleHarness(residentEnabled: true, hideDockWhenClosed: true)
        powerOffHarness.controller.handleApplicationDidFinishLaunching()
        powerOffHarness.viewModel.start()
        powerOffHarness.controller.handleMainWindowClosed()
        #expect(powerOffHarness.viewModel.isRunning)

        powerOffHarness.controller.handleSystemWillPowerOff()
        #expect(powerOffHarness.controller.isTerminating)
        #expect(powerOffHarness.viewModel.operationalStatus == .stopped)
        #expect(powerOffHarness.backend.createdSessions[0].teardownCount == 1)
        #expect(powerOffHarness.observerStopCount.value == 1)
        #expect(powerOffHarness.suddenTermination.disableCount == 1)
        #expect(powerOffHarness.suddenTermination.enableCount == 1)

        // 3. Direct applicationShouldTerminate (e.g. Cmd+Q or Dock Quit).
        let directTermHarness = makeLifecycleHarness(residentEnabled: true, hideDockWhenClosed: false)
        directTermHarness.controller.handleApplicationDidFinishLaunching()
        directTermHarness.viewModel.start()
        #expect(directTermHarness.controller.handleApplicationShouldTerminate() == .terminateNow)
        #expect(directTermHarness.viewModel.operationalStatus == .stopped)
        #expect(directTermHarness.backend.createdSessions[0].teardownCount == 1)
        #expect(directTermHarness.suddenTermination.enableCount == 1)
    }

    @Test("SuddenTerminationGuard balances disable/enable calls strictly 1:1 including on deinit")
    func suddenTerminationGuardBalance() {
        let controller = MockSuddenTerminationController()
        do {
            let guardObj = SuddenTerminationGuard(controller: controller)
            #expect(!guardObj.isProtected)

            // Repeated true/false calls never over-decrement or over-increment.
            guardObj.setProtected(true)
            guardObj.setProtected(true)
            #expect(guardObj.isProtected)
            #expect(controller.disableCount == 1)
            #expect(controller.enableCount == 0)

            guardObj.setProtected(false)
            guardObj.setProtected(false)
            #expect(!guardObj.isProtected)
            #expect(controller.disableCount == 1)
            #expect(controller.enableCount == 1)

            // Leaving protected when deallocated still restores sudden termination automatically.
            guardObj.setProtected(true)
            #expect(controller.disableCount == 2)
            #expect(controller.enableCount == 1)
        }
        #expect(controller.disableCount == 2)
        #expect(controller.enableCount == 2)
    }

    @Test("Menu bar reflects input monitor status/latency and lifecycle tears down monitor safely")
    func menuBarInputMonitorStateAndLifecycleTeardown() async {
        let inputDevice = AudioInputDevice(
            id: 301,
            uid: "usb-guitar-in",
            name: "USB Guitar",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: true
        )
        let outputDevice = AudioOutputDevice(
            id: 302,
            uid: "usb-headphones",
            name: "Studio Headphones",
            sampleRate: 48_000,
            transportType: .usb
        )
        let monitorBackend = MockResidencyInputMonitorBackend(
            outputDevice: outputDevice,
            latencyMetrics: InputMonitorLatencyMetrics(
                inputDeviceLatencySeconds: 0.002,
                audioIOBufferLatencySeconds: 0.0052,
                outputDeviceLatencySeconds: 0.0012,
                sampleRate: 48_000,
                ioBufferFrameSize: 128,
                isAggregateDevice: false,
                isMeasured: true
            )
        )
        let permissionChecker = MockResidencyMicrophonePermissionChecker(status: .authorized)
        let monitorEngine = InputMonitorAudioEngine(
            backend: monitorBackend,
            permissionChecker: permissionChecker,
            deviceCatalog: StaticResidencyInputDeviceCatalog(devices: [inputDevice]),
            currentOutputDeviceProvider: { outputDevice }
        )
        let monitorVM = InputMonitorViewModel(
            engine: monitorEngine,
            deviceObserverFactory: NoOpAudioInputDeviceObserverFactory(),
            outputDeviceProvider: { outputDevice }
        )

        let harness = makeLifecycleHarness(
            residentEnabled: true,
            hideDockWhenClosed: true,
            inputMonitor: monitorVM
        )
        harness.controller.handleApplicationDidFinishLaunching()

        PhaslitL10n.withLanguage(.en) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "Input Monitor")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == nil)
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "入力モニター")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == nil)
        }

        await harness.viewModel.inputMonitor.startMonitoringAsync()
        #expect(harness.viewModel.inputMonitor.isRunning)
        PhaslitL10n.withLanguage(.en) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "Input Monitor: ON (8.4 ms)")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == "Input: USB Guitar (8.4 ms)")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "入力モニター: ON (8.4 ms)")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == "入力: USB Guitar (8.4 ms)")
        }
        #expect(harness.suddenTermination.disableCount == 1)
        #expect(harness.suddenTermination.enableCount == 0)

        // Closing main window in resident mode keeps input monitoring active while pausing polling timers.
        harness.controller.handleMainWindowClosed()
        #expect(harness.viewModel.inputMonitor.isRunning)
        #expect(!harness.viewModel.inputMonitor.isLevelPollingTimerActive)
        #expect(!harness.viewModel.inputMonitor.isLatencyPollingTimerActive)
        PhaslitL10n.withLanguage(.en) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "Input Monitor: ON (8.4 ms)")
        }

        // Reconfiguring state updates menu bar summary cleanly.
        harness.viewModel.inputMonitor.handleEngineEvent(
            .stateChanged(
                .reconfiguring(
                    inputDevice: inputDevice,
                    bufferSize: .frames128,
                    reason: .defaultOutputDeviceChanged
                )
            )
        )
        PhaslitL10n.withLanguage(.en) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "Input Monitor (Reconnecting…)")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == "Input: USB Guitar (Reconnecting…)")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(harness.viewModel.inputMonitor.menuBarToggleLabel == "入力モニター（再接続中…）")
            #expect(harness.viewModel.inputMonitor.menuBarStatusDetail == "入力: USB Guitar（再接続中…）")
        }

        // Quitting from menu bar tears down the active input monitor session and releases sudden termination protection.
        harness.controller.requestQuit()
        #expect(!harness.viewModel.inputMonitor.isRunning)
        #expect(monitorBackend.createdSessions.count == 1)
        #expect(monitorBackend.createdSessions[0].teardownCount == 1)
        #expect(harness.suddenTermination.disableCount == 1)
        #expect(harness.suddenTermination.enableCount == 1)
    }

    // MARK: - Helpers

    private struct ViewModelFixture {
        let viewModel: PhaslitViewModel
        let backend: MockResidencyAudioBackend
        let observerStopCount: LockedCounter
        let suddenTermination: MockSuddenTerminationController
        let settingsStore: InMemorySettingsStore
    }

    @MainActor
    private final class LifecycleHarness {
        let viewModel: PhaslitViewModel
        let backend: MockResidencyAudioBackend
        let observerStopCount: LockedCounter
        let suddenTermination: MockSuddenTerminationController
        let settingsStore: InMemorySettingsStore
        let controller: AppLifecycleController

        var appliedPolicies: [AppActivationPolicy] = []
        var activateCount = 0
        var revealMainWindowCount = 0
        var terminateCount = 0

        init(fixture: ViewModelFixture) {
            self.viewModel = fixture.viewModel
            self.backend = fixture.backend
            self.observerStopCount = fixture.observerStopCount
            self.suddenTermination = fixture.suddenTermination
            self.settingsStore = fixture.settingsStore
            self.controller = AppLifecycleController(
                viewModel: fixture.viewModel,
                actions: AppLifecycleActions(
                    applyActivationPolicy: { _ in },
                    activateApplication: {},
                    revealMainWindow: {},
                    terminateApplication: {}
                )
            )
            self.controller.updateActions { [weak self] actions in
                actions.applyActivationPolicy = { [weak self] policy in
                    self?.appliedPolicies.append(policy)
                }
                actions.activateApplication = { [weak self] in
                    self?.activateCount += 1
                }
                actions.revealMainWindow = { [weak self] in
                    self?.revealMainWindowCount += 1
                }
                actions.terminateApplication = { [weak self] in
                    self?.terminateCount += 1
                }
            }
        }
    }

    private func makeViewModel(
        residentEnabled: Bool = false,
        hideDockWhenClosed: Bool = false,
        inputMonitor: InputMonitorViewModel? = nil
    ) -> ViewModelFixture {
        let backend = MockResidencyAudioBackend()
        let observerStopCount = LockedCounter()
        let suddenTermination = MockSuddenTerminationController()
        let settingsStore = InMemorySettingsStore(
            initial: PersistedAppSettings(
                menuBarResidentEnabled: residentEnabled,
                hideDockIconWhenWindowClosed: hideDockWhenClosed
            )
        )
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: backend),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            restorePersistedParameters: true,
            processFetcher: { [] },
            observerStarter: { _ in
                {
                    observerStopCount.increment()
                }
            },
            suddenTerminationController: suddenTermination,
            inputMonitor: inputMonitor
        )
        return ViewModelFixture(
            viewModel: viewModel,
            backend: backend,
            observerStopCount: observerStopCount,
            suddenTermination: suddenTermination,
            settingsStore: settingsStore
        )
    }

    private func makeLifecycleHarness(
        residentEnabled: Bool,
        hideDockWhenClosed: Bool,
        inputMonitor: InputMonitorViewModel? = nil
    ) -> LifecycleHarness {
        let fixture = makeViewModel(
            residentEnabled: residentEnabled,
            hideDockWhenClosed: hideDockWhenClosed,
            inputMonitor: inputMonitor
        )
        return LifecycleHarness(fixture: fixture)
    }
}

// MARK: - Test Doubles

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private final class MockSuddenTerminationController: SuddenTerminationControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _disableCount = 0
    private var _enableCount = 0

    var disableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _disableCount
    }

    var enableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _enableCount
    }

    func disableSuddenTermination() {
        lock.lock()
        _disableCount += 1
        lock.unlock()
    }

    func enableSuddenTermination() {
        lock.lock()
        _enableCount += 1
        lock.unlock()
    }
}

private final class MockResidencyAudioSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    private let lock = NSLock()
    private var _teardownCount = 0

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(outputDevice: AudioOutputDevice) {
        self.outputDevice = outputDevice
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockResidencyAudioBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _createdSessions: [MockResidencyAudioSession] = []

    var createdSessions: [MockResidencyAudioSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        let session = MockResidencyAudioSession(
            outputDevice: AudioOutputDevice(
                id: 77,
                uid: "StudioHeadphones",
                name: "Studio Headphones",
                sampleRate: 48_000
            )
        )
        lock.lock()
        _createdSessions.append(session)
        lock.unlock()
        return session
    }
}

private struct MockResidencyMicrophonePermissionChecker: MicrophonePermissionChecking {
    let status: MicrophonePermissionStatus
    var systemSettingsURL: URL? { nil }
    func checkStatus() -> MicrophonePermissionStatus { status }
    func requestAccess() async -> MicrophonePermissionStatus { status }
}

private struct StaticResidencyInputDeviceCatalog: AudioInputDeviceCataloging {
    let devices: [AudioInputDevice]
    func fetchInputDevices() throws -> [AudioInputDevice] { devices }
    func fetchDefaultInputDevice() throws -> AudioInputDevice? { devices.first }
}

private final class MockResidencyInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    let inputDevice: AudioInputDevice
    let outputDevice: AudioOutputDevice
    let requestedBufferSize: InputMonitorBufferSize
    let actualBufferFrameSize: UInt32
    let isAggregateDevice = false
    let latencyMetrics: InputMonitorLatencyMetrics?

    private let lock = NSLock()
    private var _teardownCount = 0

    var teardownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _teardownCount
    }

    init(
        inputDevice: AudioInputDevice,
        outputDevice: AudioOutputDevice,
        requestedBufferSize: InputMonitorBufferSize,
        latencyMetrics: InputMonitorLatencyMetrics?
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.requestedBufferSize = requestedBufferSize
        self.actualBufferFrameSize = requestedBufferSize.rawValue
        self.latencyMetrics = latencyMetrics
    }

    func teardown() {
        lock.lock()
        _teardownCount += 1
        lock.unlock()
    }
}

private final class MockResidencyInputMonitorBackend: InputMonitorBackend, @unchecked Sendable {
    let outputDevice: AudioOutputDevice
    let latencyMetrics: InputMonitorLatencyMetrics?
    private let lock = NSLock()
    private var _createdSessions: [MockResidencyInputMonitorSession] = []

    var createdSessions: [MockResidencyInputMonitorSession] {
        lock.lock()
        defer { lock.unlock() }
        return _createdSessions
    }

    init(outputDevice: AudioOutputDevice, latencyMetrics: InputMonitorLatencyMetrics?) {
        self.outputDevice = outputDevice
        self.latencyMetrics = latencyMetrics
    }

    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        let session = MockResidencyInputMonitorSession(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            requestedBufferSize: bufferSize,
            latencyMetrics: latencyMetrics
        )
        lock.lock()
        _createdSessions.append(session)
        lock.unlock()
        return session
    }
}
