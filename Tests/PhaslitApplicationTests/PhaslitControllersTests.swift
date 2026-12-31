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

@Suite("Phaslit Controllers and Formatting Tests")
@MainActor
struct PhaslitControllersTests {
    @Test("SpatialPresetController resolves persisted selection, mutates presets, and reconciles manual edits")
    func spatialPresetControllerLifecycle() throws {
        let vocalIsolate = try #require(SpatialPreset.builtInPresets.first { $0.id == "builtin.vocal-isolate" })

        // Restores selection when resolved parameters match the persisted preset.
        let matching = SpatialPresetController(
            userPresets: [],
            persistedSelectedPresetID: vocalIsolate.id,
            resolvedParameters: vocalIsolate.parameters
        )
        #expect(matching.selectedPresetID == vocalIsolate.id)
        #expect(matching.menuBarPresetLabel == vocalIsolate.name)
        #expect(!matching.canModifySelectedPreset)

        // Clears selection when resolved parameters diverge from the persisted preset.
        var divergedParams = vocalIsolate.parameters
        divergedParams.pan = 0.75
        let diverged = SpatialPresetController(
            userPresets: [],
            persistedSelectedPresetID: vocalIsolate.id,
            resolvedParameters: divergedParams
        )
        #expect(diverged.selectedPresetID == nil)
        PhaslitL10n.withLanguage(.en) {
            #expect(diverged.menuBarPresetLabel == "Custom")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(diverged.menuBarPresetLabel == "カスタム")
        }

        // Apply, save, overwrite, rename, reconcile, and delete.
        let applied = try #require(diverged.applyPreset(id: vocalIsolate.id, to: divergedParams))
        #expect(applied.matchesAudioSettings(of: vocalIsolate.parameters))
        #expect(diverged.selectedPresetID == vocalIsolate.id)
        #expect(diverged.applyPreset(id: "nonexistent", to: applied) == nil)

        var customParams = applied
        customParams.pan = -0.4
        diverged.reconcileSelection(for: customParams)
        #expect(diverged.selectedPresetID == nil)

        let created = try diverged.savePreset(name: "Lead Focus", parameters: customParams)
        #expect(diverged.selectedPresetID == created.id)
        #expect(diverged.canModifySelectedPreset)
        #expect(diverged.menuBarPresetLabel == "Lead Focus")

        customParams.width = 0.7
        let overwritten = try diverged.overwriteUserPreset(id: created.id, parameters: customParams)
        #expect(overwritten.parameters.width == 0.7)

        let renamed = try diverged.renameUserPreset(id: created.id, to: "Guitar Focus")
        #expect(renamed.name == "Guitar Focus")
        #expect(diverged.menuBarPresetLabel == "Guitar Focus")

        let deleted = try diverged.deleteUserPreset(id: created.id)
        #expect(deleted.id == created.id)
        #expect(diverged.selectedPresetID == nil)
        #expect(diverged.userPresets.isEmpty)
    }

    @Test("PhaslitFormatting covers filter summaries, channel labels, slider math, and reconfiguration notices")
    func formattingHelpers() {
        var params = SpatialParameters()
        #expect(PhaslitFormatting.formatFrequencyFilterSummary(parameters: params) == "OFF")

        params.hpfEnabled = true
        params.hpfFrequencyHz = 120.0
        #expect(PhaslitFormatting.formatFrequencyFilterSummary(parameters: params) == "HPF 120 Hz")

        params.hpfEnabled = false
        params.lpfEnabled = true
        params.lpfFrequencyHz = 8_500.0
        #expect(PhaslitFormatting.formatFrequencyFilterSummary(parameters: params) == "LPF 8.5 kHz")

        params.hpfEnabled = true
        #expect(PhaslitFormatting.formatFrequencyFilterSummary(parameters: params) == "HPF 120 Hz / LPF 8.5 kHz")

        PhaslitL10n.withLanguage(.en) {
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 1) == "Mono → Stereo")
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 2) == "Stereo")
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 6) == "6ch → Stereo")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: 0) == "0 st")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: 3) == "+3 st")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: -5) == "-5 st")
            #expect(PhaslitFormatting.formatPitchTranspose(PitchTranspose(semitones: 12)) == "+12 st")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 0) == "0 semitones")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 1) == "+1 semitone")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: -1) == "-1 semitone")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 3) == "+3 semitones")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: -5) == "-5 semitones")
            #expect(PhaslitFormatting.formatPitchTransposeLong(PitchTranspose(semitones: 12)) == "+12 semitones")
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 1) == "モノラル→ステレオ")
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 2) == "ステレオ")
            #expect(PhaslitFormatting.formatChannelSummary(channelCount: 6) == "6ch→ステレオ")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: 0) == "0 半音")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: 3) == "+3 半音")
            #expect(PhaslitFormatting.formatPitchTranspose(semitones: -5) == "-5 半音")
            #expect(PhaslitFormatting.formatPitchTranspose(PitchTranspose(semitones: 12)) == "+12 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 0) == "0 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 1) == "+1 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: -1) == "-1 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: 3) == "+3 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(semitones: -5) == "-5 半音")
            #expect(PhaslitFormatting.formatPitchTransposeLong(PitchTranspose(semitones: 12)) == "+12 半音")
        }

        #expect(PhaslitFormatting.formatPitchTransposeValue(semitones: 0) == "0")
        #expect(PhaslitFormatting.formatPitchTransposeValue(semitones: 1) == "+1")
        #expect(PhaslitFormatting.formatPitchTransposeValue(semitones: -2) == "-2")
        #expect(PhaslitFormatting.formatPitchTransposeValue(semitones: 20) == "+12")
        #expect(PhaslitFormatting.formatPitchTransposeValue(semitones: -20) == "-12")

        let normalized = PhaslitFormatting.frequencyToNormalizedSlider(1_000.0)
        let roundTripped = PhaslitFormatting.normalizedSliderToFrequency(normalized)
        #expect(abs(roundTripped - 1_000.0) < 1.0)
        #expect(PhaslitFormatting.frequencyToNormalizedSlider(.nan) == 0.0)
        #expect(
            PhaslitFormatting.normalizedSliderToFrequency(.nan) == SpatialParameters.frequencyRange.lowerBound
        )

        let deviceWithRate = AudioOutputDevice(id: 1, uid: "dev", name: "DAC", sampleRate: 96_000)
        let deviceWithoutRate = AudioOutputDevice(id: 2, uid: "dev2", name: "Speakers", sampleRate: 0)
        PhaslitL10n.withLanguage(.en) {
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .defaultOutputDeviceChanged,
                    outputDevice: deviceWithRate
                ) == "Switched output device to \"DAC (96 kHz)\"."
            )
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .outputDeviceDisconnected,
                    outputDevice: deviceWithoutRate
                ) == "Output device was disconnected; resumed audio processing on \"Speakers\"."
            )
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .sampleRateChanged(previous: 48_000, current: 96_000),
                    outputDevice: deviceWithRate
                ).contains("sample rate change")
            )
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .streamConfigurationChanged,
                    outputDevice: deviceWithRate
                ).contains("output device configuration change")
            )
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .dspConfigurationChanged,
                    outputDevice: deviceWithRate
                ).contains("quality setting change")
            )
            #expect(
                PhaslitFormatting.formatReconfiguredNotice(
                    reason: .outputDeviceSelectionChanged,
                    outputDevice: deviceWithRate
                ) == "Switched output device to \"DAC (96 kHz)\"."
            )
            #expect(
                PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: deviceWithRate)
                    == "Selected output device was disconnected; switched to System Default (DAC (96 kHz))."
            )
            #expect(
                PhaslitFormatting.formatOutputDeviceFallbackNotice(fallbackDevice: deviceWithoutRate)
                    == "Selected output device was disconnected; switched to System Default (Speakers)."
            )
        }
    }

    @Test("FilePlaybackController manages transport, speed, A-B loop, and events independently")
    func filePlaybackControllerStandalone() throws {
        let liveEngine = ProcessTapAudioEngine(backend: StubLiveBackend())
        let fileBackend = StubFileBackend()
        let fileEngine = AudioFilePlaybackEngine(backend: fileBackend)
        let coordinator = AudioInputCoordinator(liveEngine: liveEngine, fileEngine: fileEngine)

        let controller = FilePlaybackController(coordinator: coordinator)
        var rateChangeCount = 0
        var transposeChangeCount = 0
        var lastNotice: String?
        var lastError: String?
        controller.onPlaybackRateDidChange = { rateChangeCount += 1 }
        controller.onPitchTransposeDidChange = { transposeChangeCount += 1 }
        controller.onStatusNotice = { lastNotice = $0 }
        controller.onPresentError = { lastError = $0.localizedDescription }

        let url = URL(fileURLWithPath: "/tmp/controller-test.wav")
        controller.loadAudioFile(at: url)
        #expect(controller.loadedAudioFile?.fileName == "controller-test.wav")
        #expect(controller.playbackDuration == 60)

        controller.playFile()
        #expect(controller.state.isPlaying)
        #expect(controller.activeSourceName == "controller-test.wav")

        controller.setPlaybackRate(0.75)
        #expect(controller.playbackRate == 0.75)
        #expect(controller.formattedPlaybackRate == "0.75x")
        #expect(!controller.isPlaybackRateDefault)
        #expect(rateChangeCount == 1)

        #expect(!controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == .zero)
        #expect(controller.isPitchTransposeDefault)
        PhaslitL10n.withLanguage(.en) {
            #expect(controller.formattedPitchTranspose == "0 st")
        }

        // Stepping while OFF auto-enables transpose.
        controller.stepPitchTranspose(by: -1)
        #expect(controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == PitchTranspose(semitones: -1))
        PhaslitL10n.withLanguage(.en) {
            #expect(controller.formattedPitchTranspose == "-1 st")
        }
        #expect(!controller.isPitchTransposeDefault)
        #expect(transposeChangeCount == 1)

        controller.setPitchTranspose(semitones: 4)
        #expect(controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == PitchTranspose(semitones: 4))
        PhaslitL10n.withLanguage(.en) {
            #expect(controller.formattedPitchTranspose == "+4 st")
        }
        #expect(transposeChangeCount == 2)

        // Resetting to 0 preserves ON state.
        controller.resetPitchTranspose()
        #expect(controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == .zero)
        #expect(controller.isPitchTransposeDefault)
        #expect(transposeChangeCount == 3)

        // Disabling preserves semitones; resetting while OFF keeps OFF.
        controller.setPitchTranspose(semitones: 2)
        controller.setPitchTransposeEnabled(false)
        #expect(!controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == PitchTranspose(semitones: 2))
        controller.resetPitchTranspose()
        #expect(!controller.isPitchTransposeEnabled)
        #expect(controller.pitchTranspose == .zero)

        controller.setLoopPointA(at: 10)
        controller.setLoopPointB(at: 20)
        controller.setLoopEnabled(true)
        #expect(controller.isLoopEnabled)
        let expectedRange = try AudioFileLoopRange(start: 10, end: 20, fileDuration: 60)
        #expect(controller.activeLoopRange == expectedRange)

        PhaslitL10n.withLanguage(.en) {
            controller.handleEvent(
                .outputDeviceReconfigured(
                    outputDevice: AudioOutputDevice(id: 5, uid: "out", name: "Headphones", sampleRate: 48_000)
                )
            )
            #expect(lastNotice?.contains("Headphones") == true)

            controller.handleEvent(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "USB-DAC-01",
                    fallbackDevice: AudioOutputDevice(
                        id: 9,
                        uid: "sys-def",
                        name: "Built-in Output",
                        sampleRate: 48_000
                    )
                )
            )
            #expect(lastNotice?.contains("Built-in Output") == true)
            #expect(lastNotice?.contains("System Default") == true)
        }

        controller.handleEvent(.playbackError(.noFileLoaded))
        #expect(lastNotice == nil)
        #expect(lastError != nil)

        controller.shutdown()
        #expect(controller.state == .idle)
        #expect(controller.currentTime == 0)
        #expect(!controller.isLoopEnabled)
    }

    @Test("LiveCaptureController restores persisted source, handles settings deep-link, and stops cleanly")
    func liveCaptureControllerStandalone() {
        let liveEngine = ProcessTapAudioEngine(backend: StubLiveBackend())
        let fileEngine = AudioFilePlaybackEngine(backend: StubFileBackend())
        let coordinator = AudioInputCoordinator(liveEngine: liveEngine, fileEngine: fileEngine)

        let targetProcess = AudioProcess(
            id: 42,
            pid: 420,
            bundleID: "com.example.player",
            name: "Player",
            isRunning: true,
            isRunningOutput: true
        )
        let persistedSource = PersistedAudioCaptureSource(source: .process(targetProcess))
        var persistCount = 0
        var transposeChangeCount = 0
        var lastRawError: String?
        var lastNotice: String?

        let controller = LiveCaptureController(
            coordinator: coordinator,
            persistedSelectedSource: persistedSource,
            processFetcher: { [targetProcess] },
            observerStarter: { _ in {} },
            permissionChecker: StubPermissionChecker(
                status: .denied,
                url: URL(string: "x-apple.systempreferences:test")
            ),
            urlOpener: { _ in false }
        )
        controller.onPersistSettings = { persistCount += 1 }
        controller.onPitchTransposeDidChange = { transposeChangeCount += 1 }
        controller.onPresentRawError = { message, _ in lastRawError = message }
        controller.onStatusNotice = { lastNotice = $0 }

        PhaslitL10n.withLanguage(.en) {
            #expect(controller.permissionStatus == .denied)
            #expect(!controller.openAudioCaptureSettings())
            #expect(lastRawError == "Could not open System Settings automatically.")

            #expect(!controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == .zero)
            #expect(controller.isPitchTransposeDefault)
            #expect(controller.formattedPitchTranspose == "0 st")

            // Stepping while OFF auto-enables transpose.
            controller.stepPitchTranspose(by: 1)
            #expect(controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == PitchTranspose(semitones: 1))
            #expect(controller.formattedPitchTranspose == "+1 st")
            #expect(!controller.isPitchTransposeDefault)
            #expect(transposeChangeCount == 1)

            controller.setPitchTranspose(semitones: -5)
            #expect(controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == PitchTranspose(semitones: -5))
            #expect(controller.formattedPitchTranspose == "-5 st")
            #expect(transposeChangeCount == 2)

            // Resetting to 0 preserves ON state.
            controller.resetPitchTranspose()
            #expect(controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == .zero)
            #expect(controller.isPitchTransposeDefault)
            #expect(transposeChangeCount == 3)
            #expect(persistCount == 0)

            // Disabling preserves semitones; resetting while OFF keeps OFF.
            controller.setPitchTranspose(semitones: -3)
            controller.setPitchTransposeEnabled(false)
            #expect(!controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == PitchTranspose(semitones: -3))
            controller.resetPitchTranspose()
            #expect(!controller.isPitchTransposeEnabled)
            #expect(controller.pitchTranspose == .zero)
            #expect(persistCount == 0)

            controller.refreshProcesses()
            #expect(controller.selectedSource == .process(targetProcess))

            controller.selectSource(.systemAudio)
            #expect(controller.selectedSource == .systemAudio)
            #expect(persistCount == 1)

            controller.selectSource(.process(targetProcess))
            controller.handleEvent(.targetProcessTerminated(targetProcess))
            #expect(controller.selectedSource == .systemAudio)
            #expect(lastNotice?.contains("Player") == true)

            let fallbackDevice = AudioOutputDevice(id: 9, uid: "sys-def", name: "Built-in Output", sampleRate: 48_000)
            controller.handleEvent(
                .reconfigured(reason: .outputDeviceDisconnected, outputDevice: fallbackDevice)
            )
            controller.handleEvent(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "USB-DAC-01",
                    fallbackDevice: fallbackDevice
                )
            )
            #expect(lastNotice?.contains("Built-in Output") == true)
            #expect(lastNotice?.contains("System Default") == true)
        }

        controller.shutdown()
        #expect(controller.engineState == .stopped)
    }

    @Test("AppKitRunningApplicationMetadataProvider safely handles invalid and current PIDs")
    func appKitMetadataProviderSafety() throws {
        let provider = AppKitRunningApplicationMetadataProvider()
        #expect(provider.metadata(for: -1) == nil)
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let expectedApp = NSRunningApplication(processIdentifier: currentPID)
        let actual = provider.metadata(for: currentPID)
        if let expectedApp {
            let metadata = try #require(actual)
            #expect(metadata.bundleID == expectedApp.bundleIdentifier)
            #expect(metadata.localizedName == expectedApp.localizedName)
            #expect(metadata.isRegularApp == (expectedApp.activationPolicy == .regular))
        } else {
            #expect(actual == nil)
        }
    }
}

private final class StubLiveSession: AudioPassthroughSession, @unchecked Sendable {
    let outputDevice = AudioOutputDevice(id: 1, uid: "stub-out", name: "Stub Output", sampleRate: 48_000)
    func teardown() {}
}

private final class StubLiveBackend: AudioPassthroughBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _isPitchTransposeEnabled = false
    private var _pitchTranspose: PitchTranspose = .zero

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPitchTransposeEnabled
    }

    var pitchTranspose: PitchTranspose {
        lock.lock()
        defer { lock.unlock() }
        return _pitchTranspose
    }

    func setPitchTransposeEnabled(_ isEnabled: Bool) {
        lock.lock()
        _isPitchTransposeEnabled = isEnabled
        lock.unlock()
    }

    func setPitchTranspose(_ transpose: PitchTranspose) {
        lock.lock()
        _pitchTranspose = PitchTranspose(semitones: transpose.semitones)
        lock.unlock()
    }

    func startSession(for source: AudioCaptureSource) throws -> any AudioPassthroughSession {
        StubLiveSession()
    }
}

private struct StubPermissionChecker: AudioCapturePermissionChecking {
    let status: AudioCapturePermissionStatus
    let url: URL?

    var systemSettingsURL: URL? {
        url
    }

    func checkStatus() -> AudioCapturePermissionStatus {
        status
    }
}

private final class StubFileBackend: AudioFilePlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: AudioFilePlaybackState = .idle
    private var position: TimeInterval = 0
    private var rate: Float = AudioFilePlaybackSpeed.defaultRate
    private var transposeEnabled = false
    private var transpose: PitchTranspose = .zero
    private var activeLoop: AudioFileLoopRange?
    private var dspConfig: DSPConfiguration = .standard
    private let outputDevice = AudioOutputDevice(id: 2, uid: "stub-file-out", name: "Stub Monitor", sampleRate: 48_000)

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

    var isPitchTransposeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return transposeEnabled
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

    var dspConfiguration: DSPConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return dspConfig
    }

    var latencyMetrics: FilePlaybackLatencyMetrics? {
        nil
    }

    func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {}

    func loadFile(at url: URL) throws -> AudioFileMetadata {
        let metadata = AudioFileMetadata(
            url: url,
            fileName: url.lastPathComponent,
            duration: 60,
            sampleRate: 48_000,
            channelCount: 2,
            frameCount: 2_880_000,
            formatLabel: AudioFileMetadata.formatLabel(for: url)
        )
        lock.lock()
        position = 0
        activeLoop = nil
        currentState = .stopped(file: metadata)
        lock.unlock()
        return metadata
    }

    func play() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let file = currentState.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        currentState = .playing(file: file, outputDevice: outputDevice)
    }

    func pause() {
        lock.lock()
        if case .playing(let file, _) = currentState {
            currentState = .paused(file: file)
        }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        if let file = currentState.loadedFile {
            position = 0
            currentState = .stopped(file: file)
        }
        lock.unlock()
    }

    func seek(to time: TimeInterval) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let file = currentState.loadedFile else {
            throw AudioFilePlaybackError.noFileLoaded
        }
        position = min(max(time, 0), file.duration)
    }

    func setPlaybackRate(_ newRate: Float) {
        lock.lock()
        rate = AudioFilePlaybackSpeed.clamped(newRate)
        lock.unlock()
    }

    func setPitchTransposeEnabled(_ isEnabled: Bool) {
        lock.lock()
        transposeEnabled = isEnabled
        lock.unlock()
    }

    func setPitchTranspose(_ newTranspose: PitchTranspose) {
        lock.lock()
        transpose = PitchTranspose(semitones: newTranspose.semitones)
        lock.unlock()
    }

    func setLoopRange(_ range: AudioFileLoopRange?) throws {
        lock.lock()
        activeLoop = range
        lock.unlock()
    }

    func updateDSPConfiguration(_ configuration: DSPConfiguration) throws {
        lock.lock()
        dspConfig = configuration
        lock.unlock()
    }

    func releasePlaybackResources() {
        lock.lock()
        if let file = currentState.loadedFile {
            currentState = .stopped(file: file)
        }
        lock.unlock()
    }

    func unloadFile() {
        lock.lock()
        position = 0
        activeLoop = nil
        currentState = .idle
        lock.unlock()
    }
}
