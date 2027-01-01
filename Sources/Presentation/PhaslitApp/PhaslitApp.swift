import AppKit
import PhaslitApplication
import PhaslitDSP
import PhaslitLocalization
import SwiftUI

@main
struct PhaslitApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Phaslit", id: Self.mainWindowID) {
            ContentView(
                viewModel: appDelegate.viewModel,
                uiState: appDelegate.mainWindowUIState,
                onRegisterMainWindowOpener: { opener in
                    appDelegate.registerMainWindowOpener(opener)
                },
                onMainWindowAttached: { window in
                    appDelegate.handleMainWindowAttached(window)
                },
                onMainWindowClosed: { window in
                    appDelegate.handleMainWindowClosed(window)
                }
            )
        }
        .defaultSize(
            width: MainWindowLayoutMetrics.defaultWidth,
            height: MainWindowLayoutMetrics.defaultHeight
        )
        .windowResizability(.contentMinSize)
        .commands {
            PhaslitAppCommands(
                viewModel: appDelegate.viewModel,
                onOpenAudioFile: {
                    appDelegate.presentAudioFileImporter()
                }
            )
        }

        Settings {
            SettingsView(
                viewModel: appDelegate.viewModel,
                uiState: appDelegate.settingsUIState
            )
        }
        .defaultSize(
            width: SettingsLayoutMetrics.defaultWidth,
            height: SettingsLayoutMetrics.defaultHeight
        )
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarMenuContentView(
                viewModel: appDelegate.viewModel,
                onOpenMainWindow: { openMainWindow in
                    appDelegate.openMainWindow(using: openMainWindow)
                },
                onOpenSettings: { openSettings in
                    appDelegate.openSettingsWindow(using: openSettings)
                },
                onCheckForUpdates: { openSettings in
                    appDelegate.checkForUpdatesFromMenuBar(using: openSettings)
                },
                onQuit: {
                    appDelegate.quitApplication()
                }
            )
        } label: {
            MenuBarStatusLabelView(viewModel: appDelegate.viewModel)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel: PhaslitViewModel
    let lifecycleController: AppLifecycleController
    let mainWindowUIState = MainWindowUIState()
    let settingsUIState = SettingsUIState()

    private let workspaceNotificationCenter: NotificationCenter
    private let activateApplication: @MainActor () -> Void
    private weak var mainWindow: NSWindow?
    private var swiftUIOpenMainWindow: (@MainActor () -> Void)?
    private var pendingMainWindowOpener: (@MainActor () -> Void)?
    private nonisolated(unsafe) var powerOffObserverToken: (any NSObjectProtocol)?

    override convenience init() {
        let viewModel = PhaslitViewModel()
        let lifecycleController = AppLifecycleController(
            viewModel: viewModel,
            actions: AppLifecycleActions(
                applyActivationPolicy: { policy in
                    NSApp.setActivationPolicy(policy.nsActivationPolicy)
                },
                activateApplication: {
                    NSApp.activate()
                },
                revealMainWindow: {},
                terminateApplication: {
                    NSApp.terminate(nil)
                },
                presentRestrictedLaunchLocationAlert: { restriction in
                    Self.presentRestrictedLaunchLocationAlert(for: restriction)
                }
            ),
            launchLocationChecker: BundleAppLaunchLocationChecker()
        )
        self.init(
            viewModel: viewModel,
            lifecycleController: lifecycleController,
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter,
            activateApplication: {
                NSApp.activate()
            }
        )
    }

    internal init(
        viewModel: PhaslitViewModel,
        lifecycleController: AppLifecycleController,
        workspaceNotificationCenter: NotificationCenter,
        activateApplication: @escaping @MainActor () -> Void
    ) {
        self.viewModel = viewModel
        self.lifecycleController = lifecycleController
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.activateApplication = activateApplication
        super.init()

        lifecycleController.updateActions { [weak self] actions in
            actions.revealMainWindow = { [weak self] in
                self?.performRevealMainWindow()
            }
        }
    }

    deinit {
        if let token = powerOffObserverToken {
            workspaceNotificationCenter.removeObserver(token)
        }
    }

    func registerMainWindowOpener(_ opener: @escaping @MainActor () -> Void) {
        swiftUIOpenMainWindow = opener
    }

    func handleMainWindowAttached(_ window: NSWindow) {
        let isNewWindow = mainWindow !== window
        mainWindow = window
        if isNewWindow || !lifecycleController.isMainWindowOpen {
            lifecycleController.handleMainWindowOpened()
        }
    }

    func handleMainWindowClosed(_ window: NSWindow) {
        guard mainWindow === window else {
            return
        }
        mainWindow = nil
        lifecycleController.handleMainWindowClosed()
    }

    func openMainWindow(using opener: (@MainActor () -> Void)? = nil) {
        if let opener {
            swiftUIOpenMainWindow = opener
            pendingMainWindowOpener = opener
        }
        lifecycleController.openMainWindow()
        pendingMainWindowOpener = nil
    }

    /// Opens the standard macOS Settings scene and activates the app so it comes to front
    /// even when the Dock icon is hidden in resident accessory mode.
    func openSettingsWindow(tab: SettingsTab? = nil, using opener: @MainActor () -> Void) {
        if let tab {
            settingsUIState.selectedTab = tab
        }
        activateApplication()
        opener()
    }

    /// Triggers a manual update check from the menu bar, opening Settings (General)
    /// when the main window is closed so the user can see the check result.
    func checkForUpdatesFromMenuBar(using openSettings: @MainActor () -> Void) {
        viewModel.checkForUpdates(isUserInitiated: true)
        if !lifecycleController.isMainWindowOpen {
            openSettingsWindow(tab: .general, using: openSettings)
        }
    }

    /// Presents the audio file importer in the main window (revealing and deminiaturizing it first).
    func presentAudioFileImporter() {
        openMainWindow()
        viewModel.filePlaybackUIState.isImporterPresented = true
    }

    func quitApplication() {
        lifecycleController.requestQuit()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        observeSystemPowerOff()
        lifecycleController.handleApplicationDidFinishLaunching()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        lifecycleController.handleApplicationDidBecomeActive()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        lifecycleController.handleApplicationShouldTerminate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let token = powerOffObserverToken {
            workspaceNotificationCenter.removeObserver(token)
            powerOffObserverToken = nil
        }
        lifecycleController.handleApplicationWillTerminate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        lifecycleController.handleApplicationShouldTerminateAfterLastWindowClosed()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        lifecycleController.handleApplicationShouldHandleReopen(hasVisibleWindows: flag)
    }

    // MARK: - Restricted Launch Location Alert

    static func makeRestrictedLaunchLocationAlert(for restriction: AppLaunchLocationRestriction) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = PhaslitL10n.string("launchGuard.restrictedLocation.title")
        switch restriction {
        case .readOnlyVolume:
            alert.informativeText = PhaslitL10n.string("launchGuard.restrictedLocation.message.readOnlyVolume")
        case .appTranslocation:
            alert.informativeText = PhaslitL10n.string("launchGuard.restrictedLocation.message.appTranslocation")
        }
        alert.addButton(withTitle: PhaslitL10n.string("launchGuard.restrictedLocation.openApplications"))
        alert.addButton(withTitle: PhaslitL10n.string("launchGuard.restrictedLocation.quit"))
        return alert
    }

    static func presentRestrictedLaunchLocationAlert(
        for restriction: AppLaunchLocationRestriction,
        runModal: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        openApplicationsFolder: () -> Void = {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
        }
    ) {
        let alert = makeRestrictedLaunchLocationAlert(for: restriction)
        if runModal(alert) == .alertFirstButtonReturn {
            openApplicationsFolder()
        }
    }

    // MARK: - Private Helpers

    private func performRevealMainWindow() {
        if let existingWindow = mainWindow {
            if existingWindow.isMiniaturized {
                existingWindow.deminiaturize(nil)
            }
            existingWindow.makeKeyAndOrderFront(nil)
        } else {
            let opener = pendingMainWindowOpener ?? swiftUIOpenMainWindow
            opener?()
        }

        // Ensure frontmost focus after an accessory -> regular activation policy switch.
        let activate = activateApplication
        Task { @MainActor [weak self] in
            activate()
            self?.mainWindow?.makeKeyAndOrderFront(nil)
        }
    }

    private func observeSystemPowerOff() {
        guard powerOffObserverToken == nil else {
            return
        }
        powerOffObserverToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.lifecycleController.handleSystemWillPowerOff()
                }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        self?.lifecycleController.handleSystemWillPowerOff()
                    }
                }
            }
        }
    }
}
