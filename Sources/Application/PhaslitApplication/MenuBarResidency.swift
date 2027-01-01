import AppKit
import Foundation
import PhaslitLocalization

/// Visual representation of Phaslit's current operational status in the macOS menu bar.
package struct MenuBarIconPresentation: Equatable, Sendable {
    package let systemImageName: String
    package let accessibilityLabel: String
    package let statusSummary: String

    package init(status: OperationalStatus) {
        switch status {
        case .stopped:
            self.systemImageName = "waveform"
        case .active:
            self.systemImageName = "waveform.circle.fill"
        case .bypassed:
            self.systemImageName = "arrow.triangle.branch"
        case .reconfiguring:
            self.systemImageName = "arrow.triangle.2.circlepath"
        case .paused:
            self.systemImageName = "pause.circle"
        }
        self.statusSummary = status.label
        self.accessibilityLabel = PhaslitL10n.format("menuBar.icon.accessibility", status.label)
    }
}

/// Testable mirror of `NSApplication.ActivationPolicy` used for Dock icon visibility transitions.
package enum AppActivationPolicy: Equatable, Sendable {
    case regular
    case accessory

    package var nsActivationPolicy: NSApplication.ActivationPolicy {
        switch self {
        case .regular:
            return .regular
        case .accessory:
            return .accessory
        }
    }
}

/// Pure policy rules governing Dock icon visibility and window-close termination behavior.
package enum AppResidencyPolicy {
    /// Returns `.accessory` only when resident mode is enabled, the user opted to hide the Dock icon
    /// while running in the background, and the main window is currently closed.
    ///
    /// Keeping `.regular` whenever the main window is open preserves standard macOS focus,
    /// menu bar shortcuts (such as ⌘B), and sheet text-editing behavior.
    package static func activationPolicy(
        isMenuBarResidentEnabled: Bool,
        hideDockIconWhenWindowClosed: Bool,
        isMainWindowOpen: Bool
    ) -> AppActivationPolicy {
        if isMenuBarResidentEnabled && hideDockIconWhenWindowClosed && !isMainWindowOpen {
            return .accessory
        }
        return .regular
    }

    /// Determines whether closing the last regular window should terminate the application.
    package static func shouldTerminateAfterLastWindowClosed(isMenuBarResidentEnabled: Bool) -> Bool {
        !isMenuBarResidentEnabled
    }
}

/// Abstraction over `ProcessInfo.disableSuddenTermination()` / `enableSuddenTermination()`
/// so active Process Tap sessions are protected against silent OS kills on logout or shutdown.
package protocol SuddenTerminationControlling: Sendable {
    func disableSuddenTermination()
    func enableSuddenTermination()
}

/// Production `ProcessInfo`-backed sudden termination controller.
package struct ProcessInfoSuddenTerminationController: SuddenTerminationControlling {
    package init() {}

    package func disableSuddenTermination() {
        ProcessInfo.processInfo.disableSuddenTermination()
    }

    package func enableSuddenTermination() {
        ProcessInfo.processInfo.enableSuddenTermination()
    }
}

/// Thread-safe balanced guard ensuring `disableSuddenTermination` and `enableSuddenTermination`
/// are always invoked in matched 1:1 pairs, including across repeated `shutdown()` calls and `deinit`.
package final class SuddenTerminationGuard: @unchecked Sendable {
    private let controller: any SuddenTerminationControlling
    private let lock = NSLock()
    private var isDisabled = false

    package init(controller: any SuddenTerminationControlling = ProcessInfoSuddenTerminationController()) {
        self.controller = controller
    }

    deinit {
        setProtected(false)
    }

    package var isProtected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isDisabled
    }

    package func setProtected(_ protected: Bool) {
        let shouldDisable: Bool
        let shouldEnable: Bool

        lock.lock()
        if protected && !isDisabled {
            isDisabled = true
            shouldDisable = true
            shouldEnable = false
        } else if !protected && isDisabled {
            isDisabled = false
            shouldDisable = false
            shouldEnable = true
        } else {
            shouldDisable = false
            shouldEnable = false
        }
        lock.unlock()

        if shouldDisable {
            controller.disableSuddenTermination()
        } else if shouldEnable {
            controller.enableSuddenTermination()
        }
    }
}

/// Side-effect hooks invoked by `AppLifecycleController` to interact with AppKit / SwiftUI scenes.
@MainActor
package struct AppLifecycleActions {
    package var applyActivationPolicy: @MainActor (AppActivationPolicy) -> Void
    package var activateApplication: @MainActor () -> Void
    package var revealMainWindow: @MainActor () -> Void
    package var terminateApplication: @MainActor () -> Void
    package var presentRestrictedLaunchLocationAlert: @MainActor (AppLaunchLocationRestriction) -> Void

    package init(
        applyActivationPolicy: @escaping @MainActor (AppActivationPolicy) -> Void,
        activateApplication: @escaping @MainActor () -> Void,
        revealMainWindow: @escaping @MainActor () -> Void,
        terminateApplication: @escaping @MainActor () -> Void,
        presentRestrictedLaunchLocationAlert: @escaping @MainActor (AppLaunchLocationRestriction) -> Void = { _ in }
    ) {
        self.applyActivationPolicy = applyActivationPolicy
        self.activateApplication = activateApplication
        self.revealMainWindow = revealMainWindow
        self.terminateApplication = terminateApplication
        self.presentRestrictedLaunchLocationAlert = presentRestrictedLaunchLocationAlert
    }
}

/// Coordinates main window open/close lifecycle, Dock activation policy, menu bar residency,
/// and guaranteed audio teardown on quit or system shutdown.
@MainActor
package final class AppLifecycleController {
    package let viewModel: PhaslitViewModel
    private var actions: AppLifecycleActions
    private let launchLocationChecker: any AppLaunchLocationChecking

    package private(set) var isMainWindowOpen: Bool = true
    package private(set) var currentActivationPolicy: AppActivationPolicy = .regular
    package private(set) var isTerminating: Bool = false

    package init(
        viewModel: PhaslitViewModel,
        actions: AppLifecycleActions,
        launchLocationChecker: any AppLaunchLocationChecking = UnrestrictedAppLaunchLocationChecker()
    ) {
        self.viewModel = viewModel
        self.actions = actions
        self.launchLocationChecker = launchLocationChecker
        viewModel.onResidencySettingsChanged = { [weak self] in
            self?.handleResidencySettingsChanged()
        }
    }

    package func updateActions(_ transform: (inout AppLifecycleActions) -> Void) {
        transform(&actions)
    }

    package func handleApplicationDidFinishLaunching() {
        if let restriction = launchLocationChecker.inspectCurrentLaunchLocation().restriction {
            isTerminating = true
            actions.activateApplication()
            actions.presentRestrictedLaunchLocationAlert(restriction)
            viewModel.shutdown()
            actions.terminateApplication()
            return
        }
        isMainWindowOpen = true
        syncActivationPolicy(force: true)
        actions.activateApplication()
        viewModel.startObservingProcesses()
        viewModel.performLaunchUpdateCheckIfNeeded()
    }

    package func handleApplicationDidBecomeActive() {
        viewModel.handleApplicationDidBecomeActive()
    }

    package func handleMainWindowOpened() {
        isMainWindowOpen = true
        syncActivationPolicy()
    }

    package func handleMainWindowClosed() {
        isMainWindowOpen = false
        viewModel.setWindowVisible(false)

        if AppResidencyPolicy.shouldTerminateAfterLastWindowClosed(
            isMenuBarResidentEnabled: viewModel.isMenuBarResidentEnabled
        ) {
            requestQuit()
            return
        }

        syncActivationPolicy()
    }

    package func openMainWindow() {
        isMainWindowOpen = true
        syncActivationPolicy()
        actions.revealMainWindow()
        actions.activateApplication()
    }

    package func handleApplicationShouldHandleReopen(hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            openMainWindow()
        }
        return true
    }

    package func handleApplicationShouldTerminateAfterLastWindowClosed() -> Bool {
        AppResidencyPolicy.shouldTerminateAfterLastWindowClosed(
            isMenuBarResidentEnabled: viewModel.isMenuBarResidentEnabled
        )
    }

    package func requestQuit() {
        guard !isTerminating else {
            return
        }
        isTerminating = true
        viewModel.shutdown()
        actions.terminateApplication()
    }

    package func handleApplicationShouldTerminate() -> NSApplication.TerminateReply {
        isTerminating = true
        viewModel.shutdown()
        return .terminateNow
    }

    package func handleApplicationWillTerminate() {
        isTerminating = true
        viewModel.shutdown()
    }

    package func handleSystemWillPowerOff() {
        isTerminating = true
        viewModel.shutdown()
    }

    package func handleResidencySettingsChanged() {
        syncActivationPolicy()
    }

    private func syncActivationPolicy(force: Bool = false) {
        let desired = AppResidencyPolicy.activationPolicy(
            isMenuBarResidentEnabled: viewModel.isMenuBarResidentEnabled,
            hideDockIconWhenWindowClosed: viewModel.hideDockIconWhenWindowClosed,
            isMainWindowOpen: isMainWindowOpen
        )
        guard force || desired != currentActivationPolicy else {
            return
        }
        currentActivationPolicy = desired
        actions.applyActivationPolicy(desired)
    }
}
