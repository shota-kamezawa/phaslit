import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLiveCapture
import PhaslitLocalization
import Testing

@testable import PhaslitApplication

@Suite("App Update Checker Tests")
struct AppUpdateCheckerTests {
    @Test("StableSemanticVersion accepts canonical stable tags and rejects unstable or malformed versions")
    func stableSemanticVersionParsing() {
        #expect(StableSemanticVersion(strictStableTag: "v1.2.3") == StableSemanticVersion(major: 1, minor: 2, patch: 3))
        #expect(
            StableSemanticVersion(strictStableTag: "0.10.0") == StableSemanticVersion(major: 0, minor: 10, patch: 0))
        #expect(StableSemanticVersion(strictShortVersion: "2.0.1")?.tagString == "v2.0.1")
        #expect(StableSemanticVersion(strictShortVersion: "v1.2.3") == nil)

        let rejectedTags = [
            "",
            " ",
            " v1.0.0",
            "v1.0.0 ",
            "V1.0.0",
            "v01.0.0",
            "v1.02.0",
            "v1.0.03",
            "v1.0",
            "v1.0.0.1",
            "v1.0.0-beta.1",
            "1.0.0-beta.1",
            "v1.0.0-rc.1",
            "v1.0.0-alpha",
            "v1.0.0+build.1",
            "v1.0.0-beta.1+exp.sha",
            "latest",
            "v-1.0.0",
        ]
        for tag in rejectedTags {
            #expect(StableSemanticVersion(strictStableTag: tag) == nil, "Expected rejection for tag '\(tag)'")
        }

        let v09 = StableSemanticVersion(major: 0, minor: 9, patch: 0)
        let v010 = StableSemanticVersion(major: 0, minor: 10, patch: 0)
        let v100 = StableSemanticVersion(major: 1, minor: 0, patch: 0)
        #expect(v09 < v010)
        #expect(v010 < v100)
        #expect(!(v100 < v010))
    }

    @Test("CurrentAppVersion compares prerelease and build metadata against stable releases accurately")
    func currentAppVersionComparison() throws {
        let stable010 = try #require(CurrentAppVersion(versionString: "0.10.0"))
        #expect(!stable010.isPrerelease)
        #expect(stable010.isOlderThan(stable: StableSemanticVersion(major: 0, minor: 11, patch: 0)))
        #expect(!stable010.isOlderThan(stable: StableSemanticVersion(major: 0, minor: 10, patch: 0)))
        #expect(!stable010.isOlderThan(stable: StableSemanticVersion(major: 0, minor: 9, patch: 9)))

        let beta100 = try #require(CurrentAppVersion(versionString: "1.0.0-beta.1"))
        #expect(beta100.isPrerelease)
        #expect(beta100.isOlderThan(stable: StableSemanticVersion(major: 1, minor: 0, patch: 0)))
        #expect(!beta100.isOlderThan(stable: StableSemanticVersion(major: 0, minor: 10, patch: 0)))

        let withBuild = try #require(CurrentAppVersion(versionString: "0.10.0+20270101"))
        #expect(!withBuild.isPrerelease)
        #expect(!withBuild.isOlderThan(stable: StableSemanticVersion(major: 0, minor: 10, patch: 0)))

        #expect(CurrentAppVersion(versionString: "v0.10.0") == nil)
        #expect(CurrentAppVersion(versionString: "1.0.0-") == nil)
        #expect(CurrentAppVersion(versionString: "1.0.0+") == nil)
        #expect(CurrentAppVersion(versionString: " 0.10.0 ") == nil)
    }

    @Test(
        "StableReleaseSelector excludes prerelease tags, drafts, and untrusted URLs even when prerelease flag is false")
    func stableReleaseSelectorFiltering() throws {
        let repo = StableReleaseSelector.defaultRepository
        let releases: [GitHubReleaseRecord] = [
            GitHubReleaseRecord(
                tagName: "v1.0.0-beta.1",
                htmlURL: "https://github.com/\(repo)/releases/tag/v1.0.0-beta.1",
                draft: false,
                prerelease: false,
                publishedAt: "2027-01-01T00:00:00Z"
            ),
            GitHubReleaseRecord(
                tagName: "v2.0.0-rc.1",
                htmlURL: "https://github.com/\(repo)/releases/tag/v2.0.0-rc.1",
                draft: false,
                prerelease: true,
                publishedAt: "2027-01-02T00:00:00Z"
            ),
            GitHubReleaseRecord(
                tagName: "v1.5.0",
                htmlURL: "https://github.com/\(repo)/releases/tag/v1.5.0",
                draft: true,
                prerelease: false
            ),
            GitHubReleaseRecord(
                tagName: "v1.4.0",
                htmlURL: "https://github.com/\(repo)/releases/tag/v1.4.0",
                draft: false,
                prerelease: true
            ),
            GitHubReleaseRecord(
                tagName: "v1.3.0",
                htmlURL: "https://evil.example/\(repo)/releases/tag/v1.3.0",
                draft: false,
                prerelease: false
            ),
            GitHubReleaseRecord(
                tagName: "v1.2.0",
                htmlURL: "https://github.com/\(repo)/releases/tag/v1.2.0?redirect=1",
                draft: false,
                prerelease: false
            ),
            GitHubReleaseRecord(
                tagName: "v1.1.0",
                htmlURL: "https://github.com/\(repo)/releases/latest",
                draft: false,
                prerelease: false
            ),
            GitHubReleaseRecord(
                tagName: "v0.10.0",
                htmlURL: "https://github.com/\(repo)/releases/tag/v0.10.0",
                draft: false,
                prerelease: false,
                publishedAt: "2026-12-01T00:00:00Z"
            ),
            GitHubReleaseRecord(
                tagName: "v0.11.0",
                htmlURL: "https://github.com/\(repo)/releases/tag/v0.11.0",
                draft: false,
                prerelease: false,
                publishedAt: "2026-12-20T00:00:00Z"
            ),
        ]

        let evaluation = try StableReleaseSelector.evaluate(releases: releases, currentVersionString: "0.10.0")
        guard case .updateAvailable(let update) = evaluation else {
            Issue.record("Expected updateAvailable(v0.11.0), got \(evaluation)")
            return
        }
        #expect(update.version == StableSemanticVersion(major: 0, minor: 11, patch: 0))
        #expect(update.tagName == "v0.11.0")
        #expect(update.releasePageURL.absoluteString == "https://github.com/\(repo)/releases/tag/v0.11.0")

        // When only unstable releases exist, evaluation throws noStableReleaseFound.
        let unstableOnly = [releases[0], releases[1], releases[2], releases[3]]
        #expect(throws: AppUpdateCheckError.noStableReleaseFound) {
            try StableReleaseSelector.evaluate(releases: unstableOnly, currentVersionString: "0.10.0")
        }

        // URL validator double-checks tag stability even if called directly.
        #expect(
            StableReleaseSelector.validatedReleaseURL(
                "https://github.com/\(repo)/releases/tag/v1.0.0-beta.1",
                tagName: "v1.0.0-beta.1"
            ) == nil
        )
        #expect(
            StableReleaseSelector.validatedReleaseURL(
                "http://github.com/\(repo)/releases/tag/v0.11.0",
                tagName: "v0.11.0"
            ) == nil
        )
        #expect(
            StableReleaseSelector.validatedReleaseURL(
                "https://github.com/\(repo)/releases/tag/v0.11.0#section",
                tagName: "v0.11.0"
            ) == nil
        )
    }

    @Test("GitHubReleaseUpdateChecker builds expected API request and maps HTTP/JSON/network failures")
    func gitHubReleaseUpdateCheckerBehavior() async throws {
        let recordedRequest = RequestRecorder()
        let responseBody = Data(
            """
            [
              {
                "tag_name": "v1.0.0-beta.1",
                "html_url": "https://github.com/shota-kamezawa/phaslit/releases/tag/v1.0.0-beta.1",
                "draft": false,
                "prerelease": false
              },
              {
                "tag_name": "v0.12.0",
                "html_url": "https://github.com/shota-kamezawa/phaslit/releases/tag/v0.12.0",
                "draft": false,
                "prerelease": false,
                "published_at": "2027-01-01T12:00:00Z"
              }
            ]
            """.utf8
        )

        let checker = GitHubReleaseUpdateChecker { request in
            recordedRequest.store(request)
            let url = try #require(request.url)
            let http = try #require(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (responseBody, http)
        }

        let result = try await checker.checkForUpdates(currentVersionString: "0.10.0")
        let captured = try #require(recordedRequest.last)
        #expect(
            captured.url?.absoluteString
                == "https://api.github.com/repos/shota-kamezawa/phaslit/releases?per_page=30"
        )
        #expect(captured.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(captured.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
        #expect(captured.value(forHTTPHeaderField: "User-Agent") == "Phaslit/0.10.0")
        #expect(captured.timeoutInterval == 10.0)

        guard case .updateAvailable(let update) = result else {
            Issue.record("Expected v0.12.0 update, got \(result)")
            return
        }
        #expect(update.tagName == "v0.12.0")

        // Non-200 HTTP response -> unexpectedHTTPStatus.
        let statusChecker = GitHubReleaseUpdateChecker { request in
            let http = try #require(
                HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)
            )
            return (Data(), http)
        }
        await #expect(throws: AppUpdateCheckError.unexpectedHTTPStatus(403)) {
            try await statusChecker.checkForUpdates(currentVersionString: "0.10.0")
        }

        // Malformed JSON -> invalidResponse.
        let badJSONChecker = GitHubReleaseUpdateChecker { request in
            let http = try #require(
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (Data("not-json".utf8), http)
        }
        await #expect(throws: AppUpdateCheckError.invalidResponse) {
            try await badJSONChecker.checkForUpdates(currentVersionString: "0.10.0")
        }

        // Network failure -> networkFailure.
        struct FakeNetworkError: LocalizedError {
            var errorDescription: String? { "offline" }
        }
        let offlineChecker = GitHubReleaseUpdateChecker { _ in
            throw FakeNetworkError()
        }
        await #expect(throws: AppUpdateCheckError.networkFailure("offline")) {
            try await offlineChecker.checkForUpdates(currentVersionString: "0.10.0")
        }

        // Invalid current version fails fast without calling fetcher.
        let invalidCounter = CallCounter()
        let fastFailChecker = GitHubReleaseUpdateChecker { request in
            invalidCounter.increment()
            let http = try #require(
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (Data("[]".utf8), http)
        }
        await #expect(throws: AppUpdateCheckError.invalidCurrentVersion("bad")) {
            try await fastFailChecker.checkForUpdates(currentVersionString: "bad")
        }
        #expect(invalidCounter.value == 0)

        // Verify localized error descriptions embed concrete values and remain distinct.
        PhaslitL10n.withLanguage(.en) {
            let invalidVer = AppUpdateCheckError.invalidCurrentVersion("bad-ver").errorDescription
            let httpErr = AppUpdateCheckError.unexpectedHTTPStatus(503).errorDescription
            let netErr = AppUpdateCheckError.networkFailure("timeout").errorDescription
            let invalidResp = AppUpdateCheckError.invalidResponse.errorDescription
            let noStable = AppUpdateCheckError.noStableReleaseFound.errorDescription

            #expect(invalidVer?.contains("bad-ver") == true)
            #expect(httpErr?.contains("503") == true)
            #expect(netErr?.contains("timeout") == true)
            #expect(invalidResp != noStable)
            #expect(Set([invalidVer, httpErr, netErr, invalidResp, noStable].compactMap(\.self)).count == 5)
        }
    }

    @Test("PhaslitViewModel launch check respects setting, fails silently, and opens only verified update URLs")
    @MainActor
    func viewModelLaunchAndManualUpdateChecks() async throws {
        let updateURL = try #require(
            URL(string: "https://github.com/shota-kamezawa/phaslit/releases/tag/v0.12.0")
        )
        let available = AvailableAppUpdate(
            version: StableSemanticVersion(major: 0, minor: 12, patch: 0),
            tagName: "v0.12.0",
            releasePageURL: updateURL
        )

        // 1. Disabled launch check does not hit checker.
        let disabledChecker = StubUpdateChecker(result: .success(.updateAvailable(available)))
        let disabledStore = InMemorySettingsStore(
            initial: PersistedAppSettings(checkForUpdatesOnLaunch: false)
        )
        let disabledVM = makeViewModel(settingsStore: disabledStore, updateChecker: disabledChecker)
        defer { disabledVM.shutdown() }
        disabledVM.performLaunchUpdateCheckIfNeeded()
        await waitUntil { disabledChecker.callCount > 0 || disabledVM.updateStatus != .idle }
        #expect(disabledChecker.callCount == 0)
        #expect(disabledVM.availableUpdate == nil)

        // 2. Enabled launch check fails silently without setting errorMessage.
        let failingChecker = StubUpdateChecker(result: .failure(AppUpdateCheckError.networkFailure("offline")))
        let failingVM = makeViewModel(updateChecker: failingChecker)
        defer { failingVM.shutdown() }
        let failingLifecycle = AppLifecycleController(
            viewModel: failingVM,
            actions: AppLifecycleActions(
                applyActivationPolicy: { _ in },
                activateApplication: {},
                revealMainWindow: {},
                terminateApplication: {}
            )
        )
        failingLifecycle.handleApplicationDidFinishLaunching()
        await waitUntil { failingChecker.callCount == 1 && !failingVM.isCheckingForUpdates }
        #expect(failingChecker.callCount == 1)
        #expect(failingVM.errorMessage == nil)
        #expect(failingVM.updateStatus == .idle)

        // Second launch invocation is ignored.
        failingVM.performLaunchUpdateCheckIfNeeded()
        #expect(failingChecker.callCount == 1)

        // 3. Manual failure surfaces error message and failed status.
        failingVM.checkForUpdates(isUserInitiated: true)
        await waitUntil { failingChecker.callCount == 2 && !failingVM.isCheckingForUpdates }
        #expect(failingVM.errorMessage != nil)
        if case .failed(let message) = failingVM.updateStatus {
            #expect(message.contains("offline"))
        } else {
            Issue.record("Expected failed status, got \(failingVM.updateStatus)")
        }

        // 4. Update available sets notice, open opens exact validated URL, dismiss hides banner only.
        var openedURLs: [URL] = []
        let updateChecker = StubUpdateChecker(result: .success(.updateAvailable(available)))
        let updateVM = makeViewModel(
            updateChecker: updateChecker,
            urlOpener: { url in
                openedURLs.append(url)
                return true
            }
        )
        defer { updateVM.shutdown() }
        updateVM.checkForUpdates(isUserInitiated: true)
        await waitUntil { updateVM.availableUpdate == available }
        #expect(updateVM.visibleAvailableUpdateNotice == available)
        updateVM.openAvailableUpdateReleasePage()
        #expect(openedURLs == [updateURL])
        updateVM.dismissUpdateNotice()
        #expect(updateVM.visibleAvailableUpdateNotice == nil)
        #expect(updateVM.availableUpdate == available)

        // 5. Up-to-date manual check shows statusNotice.
        let upToDateChecker = StubUpdateChecker(
            result: .success(.upToDate(currentVersion: StableSemanticVersion(major: 0, minor: 10, patch: 0)))
        )
        let upToDateVM = makeViewModel(updateChecker: upToDateChecker)
        defer { upToDateVM.shutdown() }
        await PhaslitL10n.withLanguage(.en) {
            upToDateVM.checkForUpdates(isUserInitiated: true)
            await waitUntil { upToDateVM.statusNotice != nil && !upToDateVM.isCheckingForUpdates }
            #expect(upToDateVM.statusNotice?.contains("v0.10.0") == true)
            #expect(upToDateVM.updateStatus == .upToDate(version: StableSemanticVersion(major: 0, minor: 10, patch: 0)))
        }
    }

    @Test("Opening update release page surfaces manual URL when urlOpener returns false")
    @MainActor
    func openUpdateURLFailureAsync() async throws {
        let updateURL = try #require(
            URL(string: "https://github.com/shota-kamezawa/phaslit/releases/tag/v0.12.0")
        )
        let available = AvailableAppUpdate(
            version: StableSemanticVersion(major: 0, minor: 12, patch: 0),
            tagName: "v0.12.0",
            releasePageURL: updateURL
        )
        let vm = makeViewModel(
            updateChecker: StubUpdateChecker(result: .success(.updateAvailable(available))),
            urlOpener: { _ in false }
        )
        defer { vm.shutdown() }

        await PhaslitL10n.withLanguage(.en) {
            vm.checkForUpdates(isUserInitiated: false)
            await waitUntil { vm.availableUpdate == available }
            vm.openAvailableUpdateReleasePage()
            #expect(vm.errorMessage == "Could not open the release page in your browser.")
            #expect(vm.errorRecoverySuggestion?.contains(updateURL.absoluteString) == true)
        }
    }

    @MainActor
    private func makeViewModel(
        settingsStore: InMemorySettingsStore = InMemorySettingsStore(),
        updateChecker: any AppUpdateChecking,
        urlOpener: @escaping PhaslitViewModel.URLOpener = { _ in true }
    ) -> PhaslitViewModel {
        PhaslitViewModel(
            engine: ProcessTapAudioEngine(backend: NoOpUpdateTestLiveBackend()),
            parameterStore: SpatialParameterStore(),
            settingsStore: settingsStore,
            processFetcher: { [] },
            observerStarter: { _ in {} },
            urlOpener: urlOpener,
            updateChecker: updateChecker,
            currentAppVersionString: "0.10.0"
        )
    }

    @MainActor
    private func waitUntil(timeoutIterations: Int = 50, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<timeoutIterations {
            if condition() {
                return
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?

    var last: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return request
    }

    func store(_ request: URLRequest) {
        lock.lock()
        self.request = request
        lock.unlock()
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class StubUpdateChecker: AppUpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<AppUpdateCheckResult, any Error>
    private var _callCount = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    init(result: Result<AppUpdateCheckResult, any Error>) {
        self.result = result
    }

    func checkForUpdates(currentVersionString: String) async throws -> AppUpdateCheckResult {
        lock.withLock {
            _callCount += 1
        }
        return try result.get()
    }
}

private final class NoOpUpdateTestLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        NoOpUpdateTestLiveSession()
    }
}

private final class NoOpUpdateTestLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(
        id: 1,
        uid: "default-output",
        name: "Default Output",
        sampleRate: 48_000,
        isDefault: true
    )

    func teardown() {}
}
