import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLiveCapture
import Testing

@testable import PhaslitApplication

@Suite("App Launch Location Guard Tests")
struct AppLaunchLocationGuardTests {
    @Test("BundleAppLaunchLocationChecker detects read-only volumes and App Translocation launches")
    func bundleLaunchLocationInspection() {
        let applicationsURL = URL(fileURLWithPath: "/Applications/Phaslit.app", isDirectory: true)
        let normalChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { applicationsURL },
            isReadOnlyVolumeProvider: { _ in false }
        )
        let normalResult = normalChecker.inspectCurrentLaunchLocation()
        #expect(normalResult.restriction == nil)
        #expect(!normalResult.isRestricted)

        let userApplicationsURL = URL(fileURLWithPath: "/Users/alice/Applications/Phaslit.app", isDirectory: true)
        let userAppsChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { userApplicationsURL },
            isReadOnlyVolumeProvider: { _ in false }
        )
        #expect(!userAppsChecker.inspectCurrentLaunchLocation().isRestricted)

        let devBuildURL = URL(fileURLWithPath: "/Users/alice/repos/phaslit/build/Phaslit.app", isDirectory: true)
        let devBuildChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { devBuildURL },
            isReadOnlyVolumeProvider: { _ in false }
        )
        #expect(!devBuildChecker.inspectCurrentLaunchLocation().isRestricted)

        let dmgURL = URL(fileURLWithPath: "/Volumes/Phaslit/Phaslit.app", isDirectory: true)
        let dmgChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { dmgURL },
            isReadOnlyVolumeProvider: { _ in true }
        )
        let dmgResult = dmgChecker.inspectCurrentLaunchLocation()
        #expect(dmgResult.restriction == .readOnlyVolume)
        #expect(dmgResult.isRestricted)

        let translocatedURL = URL(
            fileURLWithPath: "/private/var/folders/ab/cd/T/AppTranslocation/1234/d/Phaslit.app",
            isDirectory: true
        )
        let translocatedChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { translocatedURL },
            isReadOnlyVolumeProvider: { _ in true }
        )
        let translocatedResult = translocatedChecker.inspectCurrentLaunchLocation()
        #expect(translocatedResult.restriction == .appTranslocation)
        #expect(translocatedResult.isRestricted)

        let cliURL = URL(fileURLWithPath: "/Volumes/Tools/phaslit-analyze", isDirectory: false)
        let cliChecker = BundleAppLaunchLocationChecker(
            bundleURLProvider: { cliURL },
            isReadOnlyVolumeProvider: { _ in true }
        )
        #expect(cliChecker.inspectCurrentLaunchLocation().restriction == nil)
    }

    @Test("AppLifecycleController blocks launch, alerts, and terminates when running from restricted location")
    @MainActor
    func lifecycleBlocksRestrictedLaunchLocation() {
        var observerStarts = 0
        var presentedRestrictions: [AppLaunchLocationRestriction] = []
        var activateCount = 0
        var terminateCount = 0
        let updateChecker = CountingLaunchGuardUpdateChecker()

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: NoOpLaunchGuardLiveBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: InMemorySettingsStore(initial: PersistedAppSettings(checkForUpdatesOnLaunch: true)),
            processFetcher: { [] },
            observerStarter: { _ in
                observerStarts += 1
                return {}
            },
            updateChecker: updateChecker
        )
        defer { viewModel.shutdown() }

        let dmgURL = URL(fileURLWithPath: "/Volumes/Phaslit/Phaslit.app", isDirectory: true)
        let controller = AppLifecycleController(
            viewModel: viewModel,
            actions: AppLifecycleActions(
                applyActivationPolicy: { _ in },
                activateApplication: { activateCount += 1 },
                revealMainWindow: {},
                terminateApplication: { terminateCount += 1 },
                presentRestrictedLaunchLocationAlert: { restriction in
                    presentedRestrictions.append(restriction)
                }
            ),
            launchLocationChecker: StubLaunchLocationChecker(
                inspection: AppLaunchLocationInspection(bundleURL: dmgURL, restriction: .readOnlyVolume)
            )
        )

        controller.handleApplicationDidFinishLaunching()

        #expect(controller.isTerminating)
        #expect(activateCount == 1)
        #expect(presentedRestrictions == [.readOnlyVolume])
        #expect(terminateCount == 1)
        #expect(observerStarts == 0)
        #expect(updateChecker.callCount == 0)
    }

    @Test("AppLifecycleController proceeds normally when launch location is unrestricted")
    @MainActor
    func lifecycleAllowsUnrestrictedLaunchLocation() {
        var observerStarts = 0
        var presentedRestrictions: [AppLaunchLocationRestriction] = []
        var terminateCount = 0

        let viewModel = PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: NoOpLaunchGuardLiveBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: InMemorySettingsStore(initial: PersistedAppSettings(checkForUpdatesOnLaunch: false)),
            processFetcher: { [] },
            observerStarter: { _ in
                observerStarts += 1
                return {}
            }
        )
        defer { viewModel.shutdown() }

        let controller = AppLifecycleController(
            viewModel: viewModel,
            actions: AppLifecycleActions(
                applyActivationPolicy: { _ in },
                activateApplication: {},
                revealMainWindow: {},
                terminateApplication: { terminateCount += 1 },
                presentRestrictedLaunchLocationAlert: { restriction in
                    presentedRestrictions.append(restriction)
                }
            )
        )

        controller.handleApplicationDidFinishLaunching()

        #expect(!controller.isTerminating)
        #expect(presentedRestrictions.isEmpty)
        #expect(terminateCount == 0)
        #expect(observerStarts == 1)
    }
}

private struct StubLaunchLocationChecker: AppLaunchLocationChecking {
    let inspection: AppLaunchLocationInspection

    func inspectCurrentLaunchLocation() -> AppLaunchLocationInspection {
        inspection
    }
}

private final class CountingLaunchGuardUpdateChecker: AppUpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult {
        lock.withLock {
            _callCount += 1
        }
        return .upToDate(currentVersion: StableSemanticVersion(major: 0, minor: 10, patch: 0))
    }
}

private final class NoOpLaunchGuardLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        NoOpLaunchGuardLiveSession()
    }
}

private final class NoOpLaunchGuardLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 1,
        uid: "default-output",
        name: "Default Output",
        sampleRate: 48_000,
        isDefault: true
    )

    func teardown() {}
}
