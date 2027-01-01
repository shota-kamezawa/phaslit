import AppKit
import Foundation
import PhaslitApplication
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitFilePlayback
import PhaslitLiveCapture
import PhaslitLocalization
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import PhaslitApp

@Suite("AppDelegate and View Logic Tests", .serialized)
@MainActor
struct AppDelegateTests {
    private static func makeTestAppDelegate(
        settingsStore: InMemorySettingsStore = InMemorySettingsStore(),
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> (
        delegate: AppDelegate,
        actionsRecorder: LifecycleActionsRecorder
    ) {
        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: AppDelegateTestLiveBackend()),
            fileEngine: AudioFilePlaybackEngine(backend: AppDelegateTestFileBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} }
        )
        let recorder = LifecycleActionsRecorder()
        let lifecycle = AppLifecycleController(
            viewModel: viewModel,
            actions: AppLifecycleActions(
                applyActivationPolicy: { policy in recorder.appliedPolicies.append(policy) },
                activateApplication: { recorder.lifecycleActivateCount += 1 },
                revealMainWindow: {},
                terminateApplication: { recorder.terminateCount += 1 }
            )
        )
        let delegate = AppDelegate(
            viewModel: viewModel,
            lifecycleController: lifecycle,
            workspaceNotificationCenter: notificationCenter,
            activateApplication: { recorder.delegateActivateCount += 1 }
        )
        return (delegate, recorder)
    }

    @Test("Manages main window attach/close guards, reveal deminiaturization, and SwiftUI opener fallback")
    func windowAttachCloseAndRevealFallback() async {
        let center = NotificationCenter()
        let (delegate, recorder) = Self.makeTestAppDelegate(notificationCenter: center)
        defer { delegate.viewModel.shutdown() }

        var registeredOpenerCalls = 0
        var directOpenerCalls = 0
        delegate.registerMainWindowOpener {
            registeredOpenerCalls += 1
        }

        // Opening with no attached window uses pending opener first, then registered opener.
        delegate.openMainWindow {
            directOpenerCalls += 1
        }
        #expect(directOpenerCalls == 1)

        delegate.registerMainWindowOpener {
            registeredOpenerCalls += 1
        }
        delegate.openMainWindow()
        #expect(registeredOpenerCalls == 1)

        // Attach window A; duplicate attach for same open window must not double-notify.
        let windowA = TrackingWindow()
        let windowB = TrackingWindow()
        delegate.handleMainWindowAttached(windowA)
        #expect(delegate.lifecycleController.isMainWindowOpen)

        // Closing unrelated window B must be ignored.
        delegate.handleMainWindowClosed(windowB)
        #expect(delegate.lifecycleController.isMainWindowOpen)

        // Reveal miniaturized window A -> deminiaturizes and orders front instead of calling opener.
        windowA.stubIsMiniaturized = true
        delegate.openMainWindow()
        #expect(windowA.deminiaturizeCount == 1)
        #expect(windowA.makeKeyAndOrderFrontCount >= 1)
        #expect(registeredOpenerCalls == 1)

        // Allow deferred MainActor activation Task to settle.
        await Task.yield()
        await Task.yield()
        #expect(recorder.delegateActivateCount >= 1)

        // Closing attached window A updates lifecycle state.
        delegate.handleMainWindowClosed(windowA)
        #expect(!delegate.lifecycleController.isMainWindowOpen)

        // Opening settings activates the application and invokes the provided opener.
        let activateCountBeforeSettings = recorder.delegateActivateCount
        var settingsOpenCalls = 0
        delegate.openSettingsWindow {
            settingsOpenCalls += 1
        }
        #expect(settingsOpenCalls == 1)
        #expect(recorder.delegateActivateCount == activateCountBeforeSettings + 1)

        // Checking for updates from the menu bar while the main window is closed
        // switches Settings to the General tab and opens it so results are visible.
        delegate.settingsUIState.selectedTab = .audio
        let activateCountBeforeMenuUpdate = recorder.delegateActivateCount
        var updateSettingsOpenCalls = 0
        delegate.checkForUpdatesFromMenuBar {
            updateSettingsOpenCalls += 1
        }
        #expect(updateSettingsOpenCalls == 1)
        #expect(delegate.settingsUIState.selectedTab == .general)
        #expect(recorder.delegateActivateCount == activateCountBeforeMenuUpdate + 1)

        // While the main window is open, checking for updates from the menu bar does not open Settings.
        delegate.handleMainWindowAttached(windowA)
        var settingsOpenCallsWhileMainOpen = 0
        delegate.checkForUpdatesFromMenuBar {
            settingsOpenCallsWhileMainOpen += 1
        }
        #expect(settingsOpenCallsWhileMainOpen == 0)
        delegate.handleMainWindowClosed(windowA)

        // Presenting audio file importer opens main window when closed and keeps live mode until a file is chosen.
        #expect(!delegate.lifecycleController.isMainWindowOpen)
        #expect(delegate.viewModel.inputMode == .liveCapture)
        let openerCallsBeforeImport = registeredOpenerCalls
        delegate.presentAudioFileImporter()
        #expect(registeredOpenerCalls == openerCallsBeforeImport + 1)
        #expect(delegate.viewModel.filePlaybackUIState.isImporterPresented)
        #expect(delegate.viewModel.inputMode == .liveCapture)

        // When the main window is attached and miniaturized, presenting the importer deminiaturizes and orders it front.
        delegate.viewModel.filePlaybackUIState.isImporterPresented = false
        delegate.handleMainWindowAttached(windowA)
        windowA.stubIsMiniaturized = true
        let deminiaturizeBeforeImport = windowA.deminiaturizeCount
        let orderFrontBeforeImport = windowA.makeKeyAndOrderFrontCount
        delegate.presentAudioFileImporter()
        #expect(windowA.deminiaturizeCount == deminiaturizeBeforeImport + 1)
        #expect(windowA.makeKeyAndOrderFrontCount > orderFrontBeforeImport)
        #expect(delegate.viewModel.filePlaybackUIState.isImporterPresented)
        #expect(delegate.viewModel.inputMode == .liveCapture)
    }

    @Test("Delegates NSApplicationDelegate hooks and handles system power-off notification and cleanup")
    func applicationDelegateHooksAndPowerOffNotification() {
        let center = TrackingNotificationCenter()
        let (delegate, recorder) = Self.makeTestAppDelegate(notificationCenter: center)
        defer { delegate.viewModel.shutdown() }

        let app = NSApplication.shared
        let dummyNotification = Notification(name: NSApplication.didFinishLaunchingNotification)

        delegate.applicationDidFinishLaunching(dummyNotification)
        // Calling twice must not register duplicate power-off observers.
        delegate.applicationDidFinishLaunching(dummyNotification)
        #expect(center.addedPowerOffObserverIDs.count == 1)
        #expect(center.activePowerOffObserverCount == 1)
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))

        let initialResident = delegate.viewModel.isMenuBarResidentEnabled
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app) == !initialResident)
        delegate.viewModel.isMenuBarResidentEnabled.toggle()
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app) == initialResident)
        delegate.viewModel.isMenuBarResidentEnabled = initialResident

        let shouldReopen = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        #expect(shouldReopen == true)
        #expect(delegate.lifecycleController.isMainWindowOpen == true)

        // quitApplication forwards to lifecycle controller before termination begins.
        delegate.quitApplication()
        #expect(recorder.terminateCount == 1)
        #expect(delegate.lifecycleController.isTerminating)

        // Trigger power-off notification on main thread -> lifecycle allows immediate termination.
        let powerOffCenter = TrackingNotificationCenter()
        let (powerOffDelegate, _) = Self.makeTestAppDelegate(notificationCenter: powerOffCenter)
        defer { powerOffDelegate.viewModel.shutdown() }
        powerOffDelegate.applicationDidFinishLaunching(dummyNotification)
        #expect(powerOffCenter.addedPowerOffObserverIDs.count == 1)
        #expect(powerOffCenter.activePowerOffObserverCount == 1)
        powerOffCenter.post(name: NSWorkspace.willPowerOffNotification, object: nil)
        #expect(powerOffDelegate.lifecycleController.isTerminating)
        #expect(powerOffDelegate.applicationShouldTerminate(app) == .terminateNow)

        // applicationWillTerminate removes observer and tears down lifecycle cleanly.
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        powerOffDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(delegate.lifecycleController.isTerminating)
        #expect(center.activePowerOffObserverCount == 0)
        #expect(center.removedObserverIDs == center.addedPowerOffObserverIDs)
        #expect(powerOffCenter.activePowerOffObserverCount == 0)
        #expect(powerOffCenter.removedObserverIDs == powerOffCenter.addedPowerOffObserverIDs)
    }

    @Test("Deinit removes workspace power-off observer when applicationWillTerminate was not called")
    func deinitRemovesPowerOffObserver() {
        let center = TrackingNotificationCenter()
        do {
            let (delegate, _) = Self.makeTestAppDelegate(notificationCenter: center)
            delegate.applicationDidFinishLaunching(
                Notification(name: NSApplication.didFinishLaunchingNotification)
            )
            #expect(center.addedPowerOffObserverIDs.count == 1)
            #expect(center.removedObserverIDs.isEmpty)
            delegate.viewModel.shutdown()
        }
        #expect(center.removedObserverIDs == center.addedPowerOffObserverIDs)
        #expect(center.activePowerOffObserverCount == 0)
        // Posting after delegate deallocation must not crash or trigger stale handlers.
        center.post(name: NSWorkspace.willPowerOffNotification, object: nil)
    }

    struct PresetSummaryCase: Sendable, CustomTestStringConvertible {
        let label: String
        let parameters: SpatialParameters
        let expectedPrefix: String
        let expectedSubstrings: [String]
        let forbiddenSubstrings: [String]

        var testDescription: String { label }
    }

    @Test(
        "PresetManagerSheet.summaryText formats isolate/cut modes and optional HPF/LPF filters",
        arguments: [
            PresetSummaryCase(
                label: "isolate plain without filters or gain",
                parameters: SpatialParameters(
                    pan: 0.0,
                    width: 0.35,
                    mode: .isolate,
                    depth: 1.0,
                    hpfEnabled: false,
                    lpfEnabled: false
                ),
                expectedPrefix: "Isolate / Pan ",
                expectedSubstrings: ["Width 0.35", "Strength 100%"],
                forbiddenSubstrings: ["Gain", "Low Cut", "High Cut"]
            ),
            PresetSummaryCase(
                label: "cut with makeup gain and HPF/LPF",
                parameters: SpatialParameters(
                    pan: -0.5,
                    width: 0.2,
                    mode: .cut,
                    depth: 0.8,
                    hpfEnabled: true,
                    hpfFrequencyHz: 120.0,
                    lpfEnabled: true,
                    lpfFrequencyHz: 8_000.0,
                    makeupGainDb: 4.5
                ),
                expectedPrefix: "Cut / Pan ",
                expectedSubstrings: ["Gain +4.5 dB", "Low Cut", "High Cut"],
                forbiddenSubstrings: []
            ),
            PresetSummaryCase(
                label: "motion axis isolate lead with HPF",
                parameters: SpatialParameters(
                    pan: 0.68,
                    width: 0.68,
                    mode: .isolate,
                    axis: .motion,
                    depth: 0.95,
                    hpfEnabled: true,
                    hpfFrequencyHz: 180.0
                ),
                expectedPrefix: "Motion / Isolate / Lead +0.68",
                expectedSubstrings: ["Width 0.68", "Strength 95%", "Low Cut 180 Hz"],
                forbiddenSubstrings: []
            ),
        ]
    )
    func presetSummaryTextFormatting(testCase: PresetSummaryCase) {
        // When / Then (English)
        PhaslitL10n.withLanguage(.en) {
            let text = PresetManagerSheet.summaryText(for: testCase.parameters)
            #expect(text.hasPrefix(testCase.expectedPrefix))
            for substring in testCase.expectedSubstrings {
                #expect(text.contains(substring))
            }
            for substring in testCase.forbiddenSubstrings {
                #expect(!text.contains(substring))
            }
        }
    }

    @Test(
        "Restricted launch location alert localizes copy per restriction and opens Applications only on primary button")
    func restrictedLaunchLocationAlertBehavior() {
        PhaslitL10n.withLanguage(.en) {
            let dmgAlert = AppDelegate.makeRestrictedLaunchLocationAlert(for: .readOnlyVolume)
            let translocatedAlert = AppDelegate.makeRestrictedLaunchLocationAlert(for: .appTranslocation)
            #expect(dmgAlert.alertStyle == .warning)
            #expect(dmgAlert.messageText == "Move Phaslit to Applications")
            #expect(dmgAlert.informativeText.contains(".dmg"))
            #expect(translocatedAlert.informativeText.contains("quarantined"))
            #expect(dmgAlert.informativeText != translocatedAlert.informativeText)
            #expect(dmgAlert.buttons.map(\.title) == ["Open Applications Folder", "Quit"])
        }

        PhaslitL10n.withLanguage(.ja) {
            let dmgAlert = AppDelegate.makeRestrictedLaunchLocationAlert(for: .readOnlyVolume)
            let translocatedAlert = AppDelegate.makeRestrictedLaunchLocationAlert(for: .appTranslocation)
            #expect(dmgAlert.messageText.contains("Applications"))
            #expect(dmgAlert.informativeText.contains(".dmg"))
            #expect(translocatedAlert.informativeText.contains("隔離領域"))
            #expect(dmgAlert.informativeText != translocatedAlert.informativeText)
            #expect(dmgAlert.buttons.map(\.title) == ["Applications フォルダを開く", "終了"])
        }

        var openApplicationsCount = 0
        AppDelegate.presentRestrictedLaunchLocationAlert(
            for: .readOnlyVolume,
            runModal: { _ in .alertFirstButtonReturn },
            openApplicationsFolder: { openApplicationsCount += 1 }
        )
        #expect(openApplicationsCount == 1)

        AppDelegate.presentRestrictedLaunchLocationAlert(
            for: .readOnlyVolume,
            runModal: { _ in .alertSecondButtonReturn },
            openApplicationsFolder: { openApplicationsCount += 1 }
        )
        #expect(openApplicationsCount == 1)
    }

    @Test("PresetManagerSheet.summaryText formats Japanese localized labels")
    func presetSummaryTextFormattingJapanese() {
        let parameters = SpatialParameters(
            pan: 0.68,
            width: 0.68,
            mode: .isolate,
            axis: .motion,
            depth: 0.95,
            hpfEnabled: true,
            hpfFrequencyHz: 180.0,
            lpfEnabled: true,
            lpfFrequencyHz: 8_000.0,
            makeupGainDb: 4.5
        )
        PhaslitL10n.withLanguage(.ja) {
            let text = PresetManagerSheet.summaryText(for: parameters)
            #expect(text.hasPrefix("動き / 抽出 / リード +0.68"))
            #expect(text.contains("範囲 0.68"))
            #expect(text.contains("強さ 95%"))
            #expect(text.contains("音量補正 +4.5 dB"))
            #expect(text.contains("低音カット 180 Hz"))
            #expect(text.contains("高音カット 8.0 kHz"))
        }
    }

    @Test("ContentView.handleFileDrop rejects non-file providers and loads valid file URLs")
    func contentViewHandleFileDrop() async {
        // Non-file-URL provider returns false immediately.
        let textProvider = NSItemProvider(object: "not a file" as NSString)
        let rejected = ContentView.handleFileDrop([textProvider]) { _ in
            Issue.record("Unexpected load callback for non-file provider")
        }
        #expect(!rejected)

        // Valid file URL provider returns true and delivers URL on MainActor.
        let expectedURL = URL(fileURLWithPath: "/tmp/phaslit-drop-test.wav")
        let fileProvider = NSItemProvider(object: expectedURL as NSURL)
        var loadedURL: URL?
        let accepted = ContentView.handleFileDrop([fileProvider]) { url in
            loadedURL = url
        }
        #expect(accepted)

        for _ in 0..<50 where loadedURL == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(loadedURL == expectedURL)
    }

    struct MeterFillColorCase: Sendable, CustomTestStringConvertible {
        let label: String
        let level: Double
        let expected: Color

        var testDescription: String { label }
    }

    @Test(
        "InputMonitorCompactLevelBar.meterFillColor maps normal, warning, and clip thresholds",
        arguments: [
            MeterFillColorCase(label: "normal level -> green", level: 0.2, expected: .green),
            MeterFillColorCase(
                label: "warning threshold -> orange",
                level: InputMonitorLevelMeterMath.warningThresholdNormalized,
                expected: .orange
            ),
            MeterFillColorCase(
                label: "clip threshold -> red",
                level: InputMonitorLevelMeterMath.clipThresholdNormalized,
                expected: .red
            ),
        ]
    )
    func inputMonitorCompactLevelBarColors(testCase: MeterFillColorCase) {
        // When
        let actual = InputMonitorCompactLevelBar.meterFillColor(for: testCase.level)

        // Then
        #expect(actual == testCase.expected)
    }

    struct TransposeHelpTextCase: Sendable, CustomTestStringConvertible {
        let label: String
        let transpose: PitchTranspose
        let isEnabled: Bool
        let expectedEn: String
        let expectedJa: String

        var testDescription: String { label }
    }

    @Test(
        "TransposeControlView.toggleHelpText matches enabled state and preserved semitones",
        arguments: [
            TransposeHelpTextCase(
                label: "enabled with 0 semitones",
                transpose: .zero,
                isEnabled: true,
                expectedEn: "Turn off Key shift",
                expectedJa: "キー変更をオフにする"
            ),
            TransposeHelpTextCase(
                label: "enabled with +3 semitones",
                transpose: PitchTranspose(semitones: 3),
                isEnabled: true,
                expectedEn: "Turn off Key shift",
                expectedJa: "キー変更をオフにする"
            ),
            TransposeHelpTextCase(
                label: "disabled with 0 semitones",
                transpose: .zero,
                isEnabled: false,
                expectedEn: "Turn on Key shift (keep active at 0 semitones)",
                expectedJa: "キー変更をオンにする（0 半音のまま有効を維持）"
            ),
            TransposeHelpTextCase(
                label: "disabled with +1 semitone",
                transpose: PitchTranspose(semitones: 1),
                isEnabled: false,
                expectedEn: "Turn on Key shift (apply +1 semitone)",
                expectedJa: "キー変更をオンにする（+1 半音を適用）"
            ),
            TransposeHelpTextCase(
                label: "disabled with -1 semitone",
                transpose: PitchTranspose(semitones: -1),
                isEnabled: false,
                expectedEn: "Turn on Key shift (apply -1 semitone)",
                expectedJa: "キー変更をオンにする（-1 半音を適用）"
            ),
            TransposeHelpTextCase(
                label: "disabled with -2 semitones",
                transpose: PitchTranspose(semitones: -2),
                isEnabled: false,
                expectedEn: "Turn on Key shift (apply -2 semitones)",
                expectedJa: "キー変更をオンにする（-2 半音を適用）"
            ),
        ]
    )
    func transposeControlToggleHelpText(testCase: TransposeHelpTextCase) {
        PhaslitL10n.withLanguage(.en) {
            let actual = TransposeControlView.toggleHelpText(
                transpose: testCase.transpose,
                isTransposeEnabled: testCase.isEnabled
            )
            #expect(actual == testCase.expectedEn)
        }
        PhaslitL10n.withLanguage(.ja) {
            let actual = TransposeControlView.toggleHelpText(
                transpose: testCase.transpose,
                isTransposeEnabled: testCase.isEnabled
            )
            #expect(actual == testCase.expectedJa)
        }
    }

    @Test(
        "TransposeControlView.accessibilityValueText uses singular/plural semitone labels per language",
        arguments: [
            TransposeHelpTextCase(
                label: "enabled with 0 semitones",
                transpose: .zero,
                isEnabled: true,
                expectedEn: "0 semitones (Enabled)",
                expectedJa: "0 半音（有効）"
            ),
            TransposeHelpTextCase(
                label: "enabled with +1 semitone",
                transpose: PitchTranspose(semitones: 1),
                isEnabled: true,
                expectedEn: "+1 semitone (Enabled)",
                expectedJa: "+1 半音（有効）"
            ),
            TransposeHelpTextCase(
                label: "disabled with -1 semitone",
                transpose: PitchTranspose(semitones: -1),
                isEnabled: false,
                expectedEn: "-1 semitone (Disabled)",
                expectedJa: "-1 半音（無効）"
            ),
            TransposeHelpTextCase(
                label: "disabled with -2 semitones",
                transpose: PitchTranspose(semitones: -2),
                isEnabled: false,
                expectedEn: "-2 semitones (Disabled)",
                expectedJa: "-2 半音（無効）"
            ),
        ]
    )
    func transposeControlAccessibilityValueText(testCase: TransposeHelpTextCase) {
        PhaslitL10n.withLanguage(.en) {
            let actual = TransposeControlView.accessibilityValueText(
                transpose: testCase.transpose,
                isTransposeEnabled: testCase.isEnabled
            )
            #expect(actual == testCase.expectedEn)
        }
        PhaslitL10n.withLanguage(.ja) {
            let actual = TransposeControlView.accessibilityValueText(
                transpose: testCase.transpose,
                isTransposeEnabled: testCase.isEnabled
            )
            #expect(actual == testCase.expectedJa)
        }
    }
}

// MARK: - Test Doubles

private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var _addedPowerOffObserverIDs: [ObjectIdentifier] = []
    private var _removedObserverIDs: [ObjectIdentifier] = []

    var addedPowerOffObserverIDs: [ObjectIdentifier] {
        lock.lock()
        defer { lock.unlock() }
        return _addedPowerOffObserverIDs
    }

    var removedObserverIDs: [ObjectIdentifier] {
        lock.lock()
        defer { lock.unlock() }
        return _removedObserverIDs
    }

    var activePowerOffObserverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let removedSet = Set(_removedObserverIDs)
        return _addedPowerOffObserverIDs.filter { !removedSet.contains($0) }.count
    }

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        if name == NSWorkspace.willPowerOffNotification {
            lock.lock()
            _addedPowerOffObserverIDs.append(ObjectIdentifier(token))
            lock.unlock()
        }
        return token
    }

    override func removeObserver(_ observer: Any, name aName: NSNotification.Name?, object anObject: Any?) {
        let id = ObjectIdentifier(observer as AnyObject)
        lock.lock()
        _removedObserverIDs.append(id)
        lock.unlock()
        super.removeObserver(observer, name: aName, object: anObject)
    }
}

@MainActor
private final class LifecycleActionsRecorder {
    var appliedPolicies: [AppActivationPolicy] = []
    var lifecycleActivateCount = 0
    var delegateActivateCount = 0
    var terminateCount = 0
}

private final class TrackingWindow: NSWindow {
    var stubIsMiniaturized = false
    var deminiaturizeCount = 0
    var makeKeyAndOrderFrontCount = 0

    override var isMiniaturized: Bool {
        stubIsMiniaturized
    }

    override func deminiaturize(_ sender: Any?) {
        deminiaturizeCount += 1
        stubIsMiniaturized = false
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        makeKeyAndOrderFrontCount += 1
    }
}

private final class AppDelegateTestLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    var dspConfiguration = DSPConfiguration()
    func updateDSPConfiguration(_ configuration: DSPConfiguration) {
        dspConfiguration = configuration
    }
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        fatalError("Unexpected live capture start in AppDelegateTests")
    }
}

private final class AppDelegateTestFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    var state: AudioFilePlaybackState { .idle }
    var currentTime: TimeInterval { 0 }
    var playbackRate: Float { AudioFilePlaybackSpeed.defaultRate }
    var pitchTranspose: PitchTranspose { .zero }
    var loopRange: AudioFileLoopRange? { nil }
    var latencyMetrics: FilePlaybackLatencyMetrics? { nil }
    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {}
    func loadFile(at url: URL) throws -> AudioFileMetadata {
        AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: 10.0,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 480_000,
            formatLabel: "WAV"
        )
    }
    func play() throws {}
    func pause() {}
    func stop() {}
    func seek(to time: TimeInterval) throws {}
    func setPlaybackRate(_ rate: Float) {}
    func setPitchTranspose(_ transpose: PitchTranspose) {}
    func setLoopRange(_ range: AudioFileLoopRange?) throws {}
    func releasePlaybackResources() {}
    func unloadFile() {}
}
