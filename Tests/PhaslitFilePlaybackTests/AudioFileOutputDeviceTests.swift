import AVFAudio
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import Testing

@testable import PhaslitFilePlayback

@Suite("AudioFileOutputDevice Tests")
struct AudioFileOutputDeviceTests {
    private static let builtIn = AudioOutputDevice(
        id: 10,
        uid: "built-in-speakers",
        name: "MacBook Speakers",
        outputChannelCount: 2,
        sampleRate: 48_000,
        transportType: .builtIn,
        isDefault: true
    )

    private static let usbDAC = AudioOutputDevice(
        id: 20,
        uid: "usb-dac-01",
        name: "USB Audio DAC",
        outputChannelCount: 2,
        sampleRate: 48_000,
        transportType: .usb,
        isDefault: false
    )

    private static let headphones = AudioOutputDevice(
        id: 30,
        uid: "bluetooth-headphones",
        name: "Studio Headphones",
        outputChannelCount: 2,
        sampleRate: 48_000,
        transportType: .bluetooth,
        isDefault: false
    )

    private final class MockOutputDeviceCatalog: AudioOutputDeviceCataloging, @unchecked Sendable {
        private let lock = NSLock()
        private var devices: [AudioOutputDevice]
        private var defaultDevice: AudioOutputDevice?
        private var aliveIDs: Set<AudioDeviceID>
        private var fetchDevicesCount = 0
        private var fetchDefaultCount = 0

        init(
            devices: [AudioOutputDevice],
            defaultDevice: AudioOutputDevice?
        ) {
            self.devices = devices
            self.defaultDevice = defaultDevice
            self.aliveIDs = Set(devices.map(\.id))
            if let defaultDevice {
                self.aliveIDs.insert(defaultDevice.id)
            }
        }

        var totalFetchCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return fetchDevicesCount + fetchDefaultCount
        }

        func fetchOutputDevices() throws -> [AudioOutputDevice] {
            lock.lock()
            fetchDevicesCount += 1
            let snapshot = devices
            lock.unlock()
            return snapshot
        }

        func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
            lock.lock()
            fetchDefaultCount += 1
            let snapshot = defaultDevice
            lock.unlock()
            return snapshot
        }

        func isAlive(_ deviceID: AudioDeviceID) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return aliveIDs.contains(deviceID)
        }

        func setDevices(_ newDevices: [AudioOutputDevice], defaultDevice newDefault: AudioOutputDevice?) {
            lock.lock()
            devices = newDevices
            defaultDevice = newDefault
            aliveIDs = Set(newDevices.map(\.id))
            if let newDefault {
                aliveIDs.insert(newDefault.id)
            }
            lock.unlock()
        }

        func setAlive(_ alive: Bool, for deviceID: AudioDeviceID) {
            lock.lock()
            if alive {
                aliveIDs.insert(deviceID)
            } else {
                aliveIDs.remove(deviceID)
            }
            lock.unlock()
        }
    }

    private final class MockOutputDeviceObserver: AudioOutputDeviceObserving, @unchecked Sendable {
        private let lock = NSLock()
        private let onEvent: @Sendable (AudioOutputDeviceChangeEvent) -> Void
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var isStarted = false

        init(onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void) {
            self.onEvent = onEvent
        }

        func start() {
            lock.lock()
            startCount += 1
            isStarted = true
            lock.unlock()
        }

        func stop() {
            lock.lock()
            stopCount += 1
            isStarted = false
            lock.unlock()
        }

        func emit(_ event: AudioOutputDeviceChangeEvent) {
            lock.lock()
            let active = isStarted
            lock.unlock()
            guard active else {
                return
            }
            onEvent(event)
        }
    }

    private final class MockOutputDeviceObserverFactory: AudioOutputDeviceObserverFactory, @unchecked Sendable {
        private let lock = NSLock()
        private var createdObservers: [MockOutputDeviceObserver] = []

        var observers: [MockOutputDeviceObserver] {
            lock.lock()
            defer { lock.unlock() }
            return createdObservers
        }

        var latestObserver: MockOutputDeviceObserver? {
            lock.lock()
            defer { lock.unlock() }
            return createdObservers.last
        }

        func makeObserver(
            onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
        ) -> any AudioOutputDeviceObserving {
            let observer = MockOutputDeviceObserver(onEvent: onEvent)
            lock.lock()
            createdObservers.append(observer)
            lock.unlock()
            return observer
        }
    }

    private final class AppliedDeviceRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [AudioDeviceID] = []
        private var nextError: (any Error)?

        var appliedDeviceIDs: [AudioDeviceID] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func failNext(with error: any Error) {
            lock.lock()
            nextError = error
            lock.unlock()
        }

        func apply(outputNode: AVAudioOutputNode, deviceID: AudioDeviceID) throws {
            lock.lock()
            if let error = nextError {
                nextError = nil
                lock.unlock()
                throw error
            }
            recorded.append(deviceID)
            lock.unlock()
        }
    }

    private struct Harness {
        let directory: URL
        let catalog: MockOutputDeviceCatalog
        let observerFactory: MockOutputDeviceObserverFactory
        let applier: AppliedDeviceRecorder
        let recorder: AudioFileEventRecorder
        let backend: AVAudioFilePlaybackBackend

        init(
            devices: [AudioOutputDevice] = [
                AudioFileOutputDeviceTests.builtIn,
                AudioFileOutputDeviceTests.usbDAC,
                AudioFileOutputDeviceTests.headphones,
            ],
            defaultDevice: AudioOutputDevice? = AudioFileOutputDeviceTests.builtIn,
            initialSelection: AudioOutputDeviceSelection = .systemDefault,
            debounceInterval: TimeInterval = 0.02
        ) throws {
            directory = try TestAudioFile.makeDirectory()
            catalog = MockOutputDeviceCatalog(devices: devices, defaultDevice: defaultDevice)
            observerFactory = MockOutputDeviceObserverFactory()
            applier = AppliedDeviceRecorder()
            recorder = AudioFileEventRecorder()

            let catalog = catalog
            let applier = applier
            let recorder = recorder
            backend = AVAudioFilePlaybackBackend(
                manualRendering: ManualRenderingConfiguration(sampleRate: 48_000, maximumFrameCount: 4_096),
                managesOutputDevice: true,
                outputDeviceSelection: initialSelection,
                outputDeviceCatalog: catalog,
                outputDeviceObserverFactory: observerFactory,
                isOutputDeviceAlive: { catalog.isAlive($0) },
                outputDeviceApplier: { node, deviceID in
                    try applier.apply(outputNode: node, deviceID: deviceID)
                },
                reconfigurationDebounceInterval: debounceInterval
            )
            backend.setEventHandler { recorder.record($0) }
        }

        func cleanup() {
            backend.unloadFile()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Graph Device Application & Error Cleanup

    @Test("AVAudioFilePlaybackGraph applies CurrentDevice only when enabled and wraps failures safely")
    func graphOutputDeviceApplicationAndErrorConversion() throws {
        let directory = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TestAudioFile.write(
            in: directory,
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let applier = AppliedDeviceRecorder()

        // Default offline manualRendering path does NOT apply output device or observe configuration changes.
        let offlineGraph = try AVAudioFilePlaybackGraph.build(
            for: audioFile,
            playbackRate: 1.0,
            pitchTranspose: .zero,
            isPitchTransposeEnabled: false,
            dspConfiguration: .standard,
            manualRendering: ManualRenderingConfiguration(sampleRate: 48_000, maximumFrameCount: 4_096),
            outputDeviceID: Self.usbDAC.id,
            outputDeviceApplier: { node, deviceID in
                try applier.apply(outputNode: node, deviceID: deviceID)
            },
            spectralProcessorFactory: { _, _ in nil },
            onConfigurationChange: { _ in }
        )
        #expect(applier.appliedDeviceIDs.isEmpty)
        #expect(offlineGraph.configurationObserver == nil)
        offlineGraph.dismantle()

        // Explicit output device application passes resolved AudioDeviceID.
        let managedGraph = try AVAudioFilePlaybackGraph.build(
            for: audioFile,
            playbackRate: 1.0,
            pitchTranspose: .zero,
            isPitchTransposeEnabled: false,
            dspConfiguration: .standard,
            manualRendering: ManualRenderingConfiguration(sampleRate: 48_000, maximumFrameCount: 4_096),
            outputDeviceID: Self.usbDAC.id,
            applyOutputDevice: true,
            observeConfigurationChanges: true,
            outputDeviceApplier: { node, deviceID in
                try applier.apply(outputNode: node, deviceID: deviceID)
            },
            spectralProcessorFactory: { _, _ in nil },
            onConfigurationChange: { _ in }
        )
        #expect(applier.appliedDeviceIDs == [Self.usbDAC.id])
        #expect(managedGraph.configurationObserver != nil)
        managedGraph.dismantle()

        // Applier error is converted to AudioFilePlaybackError.engineSetupFailed and resources are released.
        applier.failNext(with: AudioCaptureError.noDefaultOutputDevice)
        #expect(throws: AudioFilePlaybackError.self) {
            _ = try AVAudioFilePlaybackGraph.build(
                for: audioFile,
                playbackRate: 1.0,
                pitchTranspose: .zero,
                isPitchTransposeEnabled: false,
                dspConfiguration: .standard,
                manualRendering: ManualRenderingConfiguration(sampleRate: 48_000, maximumFrameCount: 4_096),
                outputDeviceID: Self.usbDAC.id,
                applyOutputDevice: true,
                outputDeviceApplier: { node, deviceID in
                    try applier.apply(outputNode: node, deviceID: deviceID)
                },
                spectralProcessorFactory: { _, _ in nil },
                onConfigurationChange: { _ in }
            )
        }
    }

    // MARK: - Explicit Output Selection & Active State

    @Test("Explicit output selection applies resolved AudioDeviceID and reflects activeOutputDevice in playing state")
    func explicitOutputDeviceSelectionAtStart() throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        #expect(harness.backend.outputDeviceSelection == .device(uid: Self.usbDAC.uid))
        #expect(harness.backend.state.activeOutputDevice == nil)

        try harness.backend.play()
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id])
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.backend.state.activeOutputDevice == Self.usbDAC)
        #expect(harness.observerFactory.latestObserver?.isStarted == true)

        harness.backend.stop()
        #expect(harness.backend.state.activeOutputDevice == nil)
        #expect(harness.observerFactory.latestObserver?.isStarted == false)
    }

    // MARK: - Preserving Position, A-B Loop, Speed, and Transpose Across Switches

    @Test("Switching output device while playing preserves position, A-B loop, speed, and transpose")
    func switchingOutputWhilePlayingPreservesAllPlaybackState() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.writeSegmentedTones(
            in: harness.directory,
            segments: [
                (duration: 1.0, frequencyHz: 600),
                (duration: 1.0, frequencyHz: 1_600),
                (duration: 1.0, frequencyHz: 3_000),
            ]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 1.0, end: 2.0, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        harness.backend.setPlaybackRate(0.75)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -2))
        harness.backend.setPitchTransposeEnabled(true)
        try harness.backend.seek(to: 1.2)
        try harness.backend.play()

        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])
        _ = try harness.backend.renderOffline(frames: 16_384)
        let positionBeforeSwitch = harness.backend.currentTime
        #expect(positionBeforeSwitch >= 1.2)
        #expect(positionBeforeSwitch <= 2.0)

        // Switch to explicit USB DAC while playing.
        harness.backend.setOutputDeviceSelection(.device(uid: Self.usbDAC.uid))
        #expect(harness.backend.outputDeviceSelection == .device(uid: Self.usbDAC.uid))
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.usbDAC.id])
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 0.75)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -2))
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(harness.backend.graph?.timePitch.rate == 0.75)
        #expect(harness.backend.graph?.timePitch.pitch == -200)
        #expect(harness.backend.graph?.timePitch.bypass == false)
        #expect(abs(harness.backend.currentTime - positionBeforeSwitch) < 0.05)
        #expect(harness.recorder.events.contains(.outputDeviceReconfigured(outputDevice: Self.usbDAC)))

        // Audio continues rendering cleanly on the rebuilt graph.
        let renderedAfterSwitch = try harness.backend.renderOffline(frames: 16_384)
        let allFinite = renderedAfterSwitch.left.allSatisfy(\.isFinite)
        #expect(allFinite)
        #expect(ToneAnalysis.peak(renderedAfterSwitch.left, range: 4_096..<16_000) > 0.02)

        // Switch back to .systemDefault while playing.
        harness.backend.setOutputDeviceSelection(.systemDefault)
        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.usbDAC.id, Self.builtIn.id])
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 0.75)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -2))
        #expect(harness.backend.isPitchTransposeEnabled == true)
    }

    @Test("Switching output device while paused or stopped preserves state and applies on next play")
    func switchingOutputWhilePausedAndStopped() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)

        // Switch while stopped: stores selection without starting playback.
        harness.backend.setOutputDeviceSelection(.device(uid: Self.headphones.uid))
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.applier.appliedDeviceIDs.isEmpty)

        // Start playback -> applies headphones.
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 2.5, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        harness.backend.setPlaybackRate(1.25)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: 3))
        harness.backend.setPitchTransposeEnabled(true)
        try harness.backend.seek(to: 0.8)
        try harness.backend.play()
        #expect(harness.applier.appliedDeviceIDs == [Self.headphones.id])
        _ = try harness.backend.renderOffline(frames: 12_000)

        // Pause and switch to USB DAC: stays paused, preserves position/loop/speed/transpose.
        harness.backend.pause()
        let pausedTime = harness.backend.currentTime
        #expect(harness.backend.state == .paused(file: metadata))
        #expect(harness.observerFactory.latestObserver?.isStarted == false)

        harness.backend.setOutputDeviceSelection(.device(uid: Self.usbDAC.uid))
        #expect(harness.backend.state == .paused(file: metadata))
        #expect(harness.backend.currentTime == pausedTime)
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 3))
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(harness.applier.appliedDeviceIDs == [Self.headphones.id])

        // Resuming rebuilds on USB DAC from the preserved paused position.
        try harness.backend.play()
        #expect(harness.applier.appliedDeviceIDs == [Self.headphones.id, Self.usbDAC.id])
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(abs(harness.backend.currentTime - pausedTime) < 0.05)
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 3))
        #expect(harness.backend.isPitchTransposeEnabled == true)
    }

    @Test("Switching between systemDefault and the same effective device skips graph rebuild while playing")
    func sameEffectiveDeviceSwitchSkipsGraphRebuild() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let engineBeforeSwitch = try #require(harness.backend.graph?.engine)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])

        // While playing, switching .systemDefault -> explicit builtIn does not rebuild or emit reconfigured.
        harness.backend.setOutputDeviceSelection(.device(uid: Self.builtIn.uid))
        #expect(harness.backend.outputDeviceSelection == .device(uid: Self.builtIn.uid))
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(harness.backend.graph?.engine === engineBeforeSwitch)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])
        #expect(!harness.recorder.events.contains(.outputDeviceReconfigured(outputDevice: Self.builtIn)))

        // Switching back to .systemDefault also skips rebuild while default is still builtIn.
        harness.backend.setOutputDeviceSelection(.systemDefault)
        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(harness.backend.graph?.engine === engineBeforeSwitch)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])
        #expect(!harness.recorder.events.contains(.outputDeviceReconfigured(outputDevice: Self.builtIn)))
    }

    // MARK: - Follow Default vs Pinned Behavior

    @Test("System default follows OS default changes while pinned device ignores OS default changes")
    func followDefaultVsPinnedDefaultChangeBehavior() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))

        // 1. In .systemDefault mode, OS default change triggers reconfiguration to new default.
        let newDefault = AudioOutputDevice(
            id: Self.headphones.id,
            uid: Self.headphones.uid,
            name: Self.headphones.name,
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .bluetooth,
            isDefault: true
        )
        harness.catalog.setDevices([newDefault, Self.builtIn, Self.usbDAC], defaultDevice: newDefault)
        harness.observerFactory.latestObserver?.emit(.defaultOutputDeviceChanged)

        let followed = await waitUntil {
            harness.backend.state.activeOutputDevice?.uid == Self.headphones.uid
        }
        #expect(followed)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.headphones.id])
        #expect(harness.recorder.events.contains(.outputDeviceReconfigured(outputDevice: newDefault)))

        // 2. Pin to USB DAC; subsequent OS default output changes must be ignored.
        harness.backend.setOutputDeviceSelection(.device(uid: Self.usbDAC.uid))
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.headphones.id, Self.usbDAC.id])
        let countBeforeDefaultSwitch = harness.applier.appliedDeviceIDs.count

        harness.catalog.setDevices([Self.builtIn, Self.usbDAC], defaultDevice: Self.builtIn)
        harness.observerFactory.latestObserver?.emit(.defaultOutputDeviceChanged)
        // Unrelated device list change while USB DAC remains alive must also be ignored.
        harness.observerFactory.latestObserver?.emit(.deviceListChanged)

        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(harness.applier.appliedDeviceIDs.count == countBeforeDefaultSwitch)
        #expect(harness.backend.outputDeviceSelection == .device(uid: Self.usbDAC.uid))
        #expect(harness.backend.state.activeOutputDevice?.uid == Self.usbDAC.uid)
    }

    // MARK: - Unplug & Start-Time Fallback

    @Test("Unplugging pinned output device falls back to system default, notifies, and preserves playback state")
    func unplugPinnedDeviceFallsBackToSystemDefault() async throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 4.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 2.5, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        harness.backend.setPlaybackRate(0.8)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -3))
        harness.backend.setPitchTransposeEnabled(true)
        try harness.backend.seek(to: 1.0)
        try harness.backend.play()

        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        _ = try harness.backend.renderOffline(frames: 12_000)
        let positionBeforeUnplug = harness.backend.currentTime

        // Unplug USB DAC and emit HAL device list change.
        harness.catalog.setDevices([Self.builtIn, Self.headphones], defaultDevice: Self.builtIn)
        harness.observerFactory.latestObserver?.emit(.deviceListChanged)

        let fellBack = await waitUntil {
            harness.backend.outputDeviceSelection == .systemDefault
                && harness.backend.state.activeOutputDevice?.uid == Self.builtIn.uid
        }
        #expect(fellBack)
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id, Self.builtIn.id])
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: Self.usbDAC.uid,
                    fallbackDevice: Self.builtIn
                )
            )
        )
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 0.8)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -3))
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(abs(harness.backend.currentTime - positionBeforeUnplug) < 0.05)

        // After falling back to .systemDefault, subsequent OS default changes are followed.
        let nextDefault = AudioOutputDevice(
            id: Self.headphones.id,
            uid: Self.headphones.uid,
            name: Self.headphones.name,
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .bluetooth,
            isDefault: true
        )
        harness.catalog.setDevices([nextDefault, Self.builtIn], defaultDevice: nextDefault)
        harness.observerFactory.latestObserver?.emit(.defaultOutputDeviceChanged)
        let followedNext = await waitUntil {
            harness.backend.state.activeOutputDevice?.uid == Self.headphones.uid
        }
        #expect(followedNext)
    }

    @Test("Missing pinned output device at play start falls back to system default and emits fallback event")
    func missingPinnedDeviceAtStartFallsBackToSystemDefault() throws {
        let harness = try Harness(initialSelection: .device(uid: "missing-usb-dac"))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 1.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()

        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "missing-usb-dac",
                    fallbackDevice: Self.builtIn
                )
            )
        )
    }

    // MARK: - Coalescing Observer & ConfigurationChange Notifications

    @Test("Simultaneous HAL observer and AVAudioEngineConfigurationChange events coalesce without duplicate rebuilds")
    func coalescesObserverAndConfigurationChangeNotifications() async throws {
        let harness = try Harness(debounceInterval: 0.04)
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        _ = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        let initialEngineID = try #require(harness.backend.graph.map { ObjectIdentifier($0.engine) })
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id])

        // Simulate simultaneous default change, device list change, and AVAudioEngineConfigurationChange.
        let nextDefault = AudioOutputDevice(
            id: Self.usbDAC.id,
            uid: Self.usbDAC.uid,
            name: Self.usbDAC.name,
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: true
        )
        harness.catalog.setDevices([nextDefault, Self.builtIn], defaultDevice: nextDefault)
        harness.observerFactory.latestObserver?.emit(.defaultOutputDeviceChanged)
        harness.observerFactory.latestObserver?.emit(.deviceListChanged)
        harness.backend.handleConfigurationChange(engineID: initialEngineID)

        let reconfigured = await waitUntil {
            harness.backend.state.activeOutputDevice?.uid == Self.usbDAC.uid
        }
        #expect(reconfigured)

        // Wait past debounce window to ensure no duplicate rebuild fires.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.usbDAC.id])
        let reconfiguredEvents = harness.recorder.events.filter {
            if case .outputDeviceReconfigured = $0 { return true }
            return false
        }
        #expect(reconfiguredEvents.count == 1)

        // A late duplicate defaultOutputDeviceChanged for the already-active device is ignored as a no-op.
        harness.observerFactory.latestObserver?.emit(.defaultOutputDeviceChanged)
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(harness.applier.appliedDeviceIDs == [Self.builtIn.id, Self.usbDAC.id])
    }

    // MARK: - Offline Manual Rendering Non-Interference & Failure Handling

    @Test("ManualRenderingConfiguration skips CurrentDevice application, catalog queries, and HAL observation")
    func manualRenderingDoesNotTouchOutputDeviceManagement() throws {
        let directory = try TestAudioFile.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TestAudioFile.write(
            in: directory,
            duration: 0.5,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let catalog = MockOutputDeviceCatalog(devices: [], defaultDevice: nil)
        let observerFactory = MockOutputDeviceObserverFactory()

        // Use the public package init with manualRendering; even with a missing pinned UID and empty catalog,
        // offline rendering must succeed untouched.
        let backend = AVAudioFilePlaybackBackend(
            manualRendering: ManualRenderingConfiguration(sampleRate: 48_000, maximumFrameCount: 4_096),
            outputDeviceSelection: .device(uid: "nonexistent-device"),
            outputDeviceCatalog: catalog,
            outputDeviceObserverFactory: observerFactory
        )
        defer { backend.unloadFile() }

        let metadata = try backend.loadFile(at: url)
        try backend.play()
        #expect(backend.state == .playing(file: metadata, outputDevice: nil))
        #expect(catalog.totalFetchCount == 0)
        #expect(observerFactory.observers.isEmpty)

        backend.setOutputDeviceSelection(.device(uid: "another-missing-device"))
        #expect(backend.outputDeviceSelection == .device(uid: "another-missing-device"))
        #expect(backend.state == .playing(file: metadata, outputDevice: nil))
        #expect(catalog.totalFetchCount == 0)
        #expect(observerFactory.observers.isEmpty)

        let rendered = try backend.renderOffline(frames: 8_192)
        #expect(rendered.left.count == 8_192)
    }

    @Test("Failed output device switch stops playback cleanly, releases resources, and emits playbackError")
    func failedOutputDeviceSwitchEmitsErrorAndStops() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 2.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        #expect(harness.backend.state.isPlaying)

        harness.applier.failNext(with: AudioFilePlaybackError.engineSetupFailed(description: "device rejected"))
        harness.backend.setOutputDeviceSelection(.device(uid: Self.usbDAC.uid))

        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.backend.graph == nil)
        #expect(harness.observerFactory.latestObserver?.isStarted == false)
        let hasErrorEvent = harness.recorder.events.contains {
            if case .playbackError = $0 { return true }
            return false
        }
        #expect(hasErrorEvent)
    }

    @Test("Resuming from pause preserves activeOutputDevice and falls back if pinned device vanished while paused")
    func resumeFromPausePreservesOrFallsBackOutputDevice() throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id])

        // Pause and resume with the same device still alive: reuses graph and restores activeOutputDevice.
        harness.backend.pause()
        #expect(harness.backend.state == .paused(file: metadata))
        try harness.backend.play()
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id])

        // Pause, unplug USB DAC while paused, then resume -> falls back to system default and rebuilds graph.
        harness.backend.pause()
        harness.catalog.setDevices([Self.builtIn], defaultDevice: Self.builtIn)
        try harness.backend.play()
        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id, Self.builtIn.id])
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: Self.usbDAC.uid,
                    fallbackDevice: Self.builtIn
                )
            )
        )
    }

    @Test("Non-alive pinned device and missing or blank UID switches fall back to system default")
    func nonAliveAndMissingOrBlankUIDFallback() async throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))

        // Device remains in catalog list but reports isAlive == false -> automatic fallback on deviceListChanged.
        harness.catalog.setAlive(false, for: Self.usbDAC.id)
        harness.observerFactory.latestObserver?.emit(.deviceListChanged)

        let fellBackFromNonAlive = await waitUntil {
            harness.backend.outputDeviceSelection == .systemDefault
                && harness.backend.state.activeOutputDevice?.uid == Self.builtIn.uid
        }
        #expect(fellBackFromNonAlive)
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: Self.usbDAC.uid,
                    fallbackDevice: Self.builtIn
                )
            )
        )

        // Switching to a missing UID while playing falls back immediately with that UID.
        harness.backend.setOutputDeviceSelection(.device(uid: "missing-dac"))
        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: "missing-dac",
                    fallbackDevice: Self.builtIn
                )
            )
        )

        // Switching to a whitespace-only UID while playing falls back with unavailableDeviceUID == nil.
        harness.backend.setOutputDeviceSelection(.device(uid: "   "))
        #expect(harness.backend.outputDeviceSelection == .systemDefault)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.builtIn))
        #expect(
            harness.recorder.events.contains(
                .outputDeviceFallbackToSystemDefault(
                    unavailableDeviceUID: nil,
                    fallbackDevice: Self.builtIn
                )
            )
        )
    }

    @Test("Configuration change while paused releases graph and preserves state until resume")
    func configurationChangeWhilePausedPreservesState() throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.5, end: 2.5, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        harness.backend.setPlaybackRate(1.25)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: 2))
        harness.backend.setPitchTransposeEnabled(true)
        try harness.backend.seek(to: 0.9)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 8_192)

        harness.backend.pause()
        let pausedTime = harness.backend.currentTime
        let pausedEngineID = try #require(harness.backend.graph.map { ObjectIdentifier($0.engine) })

        harness.backend.handleConfigurationChange(engineID: pausedEngineID)
        #expect(harness.backend.state == .paused(file: metadata))
        #expect(harness.backend.graph == nil)
        #expect(harness.backend.currentTime == pausedTime)
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 2))
        #expect(harness.backend.isPitchTransposeEnabled == true)

        try harness.backend.play()
        #expect(harness.backend.graph != nil)
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id, Self.usbDAC.id])
        #expect(abs(harness.backend.currentTime - pausedTime) < 0.05)
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 1.25)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: 2))
        #expect(harness.backend.isPitchTransposeEnabled == true)
    }

    @Test("Configuration change while pinned playing rebuilds graph and preserves state")
    func configurationChangeWhilePinnedPlayingRebuildsAndPreservesState() async throws {
        let harness = try Harness(initialSelection: .device(uid: Self.usbDAC.uid))
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 3.0,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        let loopRange = try AudioFileLoopRange(start: 0.4, end: 2.2, fileDuration: metadata.duration)
        try harness.backend.setLoopRange(loopRange)
        harness.backend.setPlaybackRate(0.85)
        harness.backend.setPitchTranspose(PitchTranspose(semitones: -4))
        harness.backend.setPitchTransposeEnabled(true)
        try harness.backend.seek(to: 0.7)
        try harness.backend.play()
        _ = try harness.backend.renderOffline(frames: 8_192)
        let positionBefore = harness.backend.currentTime
        let initialEngineID = try #require(harness.backend.graph.map { ObjectIdentifier($0.engine) })

        harness.backend.handleConfigurationChange(engineID: initialEngineID)
        let rebuilt = await waitUntil {
            guard let currentGraph = harness.backend.graph else {
                return false
            }
            return ObjectIdentifier(currentGraph.engine) != initialEngineID
        }
        #expect(rebuilt)
        #expect(harness.backend.outputDeviceSelection == .device(uid: Self.usbDAC.uid))
        #expect(harness.backend.state == .playing(file: metadata, outputDevice: Self.usbDAC))
        #expect(harness.applier.appliedDeviceIDs == [Self.usbDAC.id, Self.usbDAC.id])
        #expect(harness.recorder.events.contains(.outputDeviceReconfigured(outputDevice: Self.usbDAC)))
        #expect(harness.backend.loopRange == loopRange)
        #expect(harness.backend.playbackRate == 0.85)
        #expect(harness.backend.pitchTranspose == PitchTranspose(semitones: -4))
        #expect(harness.backend.isPitchTransposeEnabled == true)
        #expect(abs(harness.backend.currentTime - positionBefore) < 0.05)
    }

    @Test("Non-loop reconfiguration and DSP update at EOF finish cleanly without zero-frame scheduling")
    func reconfigurationAndDSPUpdateAtEOFTransitionToStopped() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let url = try TestAudioFile.write(
            in: harness.directory,
            duration: 0.2,
            tones: [TestAudioFile.Tone(frequencyHz: 1_000), TestAudioFile.Tone(frequencyHz: 1_000)]
        )
        let metadata = try harness.backend.loadFile(at: url)
        try harness.backend.play()

        // Force exact EOF position deterministically before invoking reconfiguration.
        harness.backend.transact { events in
            harness.backend.scheduledStartFrame = metadata.frameCount
            harness.backend.reconfigurePlaybackLocked(
                metadata: metadata,
                emitReconfiguredEvent: true,
                events: &events
            )
        }
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.recorder.finishedCount == 1)

        // Same EOF safety check for updateDSPConfiguration while playing without a loop.
        try harness.backend.play()
        harness.backend.lock.lock()
        harness.backend.scheduledStartFrame = metadata.frameCount
        harness.backend.lock.unlock()
        try harness.backend.updateDSPConfiguration(DSPConfiguration(fftSize: 1_024, hopSize: 256))
        #expect(harness.backend.state == .stopped(file: metadata))
        #expect(harness.backend.graph == nil)
        #expect(harness.recorder.finishedCount == 2)
    }

    @Test("AudioFilePlaybackBackend protocol default output device API stays backward compatible")
    func protocolDefaultOutputDeviceBackwardCompatibility() {
        final class MinimalFilePlaybackBackend: AudioFilePlaybackBackend, @unchecked Sendable {
            var state: AudioFilePlaybackState { .idle }
            var currentTime: TimeInterval { 0 }
            var playbackRate: Float { 1.0 }
            var loopRange: AudioFileLoopRange? { nil }
            func setEventHandler(_ handler: (@Sendable (AudioFilePlaybackEvent) -> Void)?) {}
            func loadFile(at url: URL) throws -> AudioFileMetadata { throw AudioFilePlaybackError.noFileLoaded }
            func play() throws {}
            func pause() {}
            func stop() {}
            func seek(to time: TimeInterval) throws {}
            func setPlaybackRate(_ rate: Float) {}
            func setLoopRange(_ range: AudioFileLoopRange?) throws {}
            func releasePlaybackResources() {}
            func unloadFile() {}
        }

        let minimal: any AudioFilePlaybackBackend = MinimalFilePlaybackBackend()
        #expect(minimal.outputDeviceSelection == .systemDefault)
        minimal.setOutputDeviceSelection(.device(uid: "ignored-device"))
        #expect(minimal.outputDeviceSelection == .systemDefault)
    }

    @Test("AudioFilePlaybackEngine convenience initializer forwards outputDeviceSelection")
    func engineConvenienceInitializerForwardsOutputDeviceSelection() {
        let store = SpatialParameterStore()
        let engine = AudioFilePlaybackEngine(
            parameterStore: store,
            outputDeviceSelection: .device(uid: "usb-dac-01")
        )
        #expect(engine.outputDeviceSelection == .device(uid: "usb-dac-01"))
        #expect(engine.activeOutputDevice == nil)
        engine.setOutputDeviceSelection(.systemDefault)
        #expect(engine.outputDeviceSelection == .systemDefault)
    }
}
