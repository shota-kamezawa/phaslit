import CoreAudio
import Foundation
import Testing

@testable import PhaslitCoreAudioHAL

private final class MockOutputHALPropertyListenerBackend: HALPropertyListenerBackend, @unchecked Sendable {
    struct Entry {
        let token: HALPropertyListenerToken
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var failingSelectors: Set<AudioObjectPropertySelector>
    private var activeEntries: [UUID: Entry] = [:]
    private(set) var addedAddresses: [AudioObjectPropertyAddress] = []
    private(set) var removedTokens: [HALPropertyListenerToken] = []
    var onAddListener: (@Sendable (Int) -> Void)?

    init(failingSelectors: Set<AudioObjectPropertySelector> = []) {
        self.failingSelectors = failingSelectors
    }

    func addListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> HALPropertyListenerToken? {
        lock.lock()
        addedAddresses.append(address)
        let currentCount = addedAddresses.count
        let callback = onAddListener
        guard !failingSelectors.contains(address.mSelector) else {
            lock.unlock()
            return nil
        }
        let token = HALPropertyListenerToken(
            id: UUID(),
            objectID: objectID,
            address: address,
            queue: queue,
            block: nil
        )
        activeEntries[token.id] = Entry(token: token, handler: handler)
        lock.unlock()
        callback?(currentCount)
        return token
    }

    func capturedHandler(selector: AudioObjectPropertySelector) -> (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return activeEntries.values.first { $0.token.address.mSelector == selector }?.handler
    }

    func removeListener(_ token: HALPropertyListenerToken) {
        lock.lock()
        defer { lock.unlock() }
        removedTokens.append(token)
        activeEntries.removeValue(forKey: token.id)
    }

    func fire(selector: AudioObjectPropertySelector) {
        lock.lock()
        let handlers = activeEntries.values
            .filter { $0.token.address.mSelector == selector }
            .map(\.handler)
        lock.unlock()

        for handler in handlers {
            handler()
        }
    }

    var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeEntries.count
    }

    var addedSelectors: [AudioObjectPropertySelector] {
        lock.lock()
        defer { lock.unlock() }
        return addedAddresses.map(\.mSelector)
    }

    var removedSelectors: [AudioObjectPropertySelector] {
        lock.lock()
        defer { lock.unlock() }
        return removedTokens.map(\.address.mSelector)
    }
}

private final class OutputEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AudioOutputDeviceChangeEvent] = []

    func append(_ event: AudioOutputDeviceChangeEvent) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(event)
    }

    var events: [AudioOutputDeviceChangeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private struct MockOutputDeviceCatalog: AudioOutputDeviceCataloging {
    let devices: [AudioOutputDevice]
    let defaultDevice: AudioOutputDevice?
    let fetchDefaultError: (any Error)?

    init(
        devices: [AudioOutputDevice],
        defaultDevice: AudioOutputDevice?,
        fetchDefaultError: (any Error)? = nil
    ) {
        self.devices = devices
        self.defaultDevice = defaultDevice
        self.fetchDefaultError = fetchDefaultError
    }

    func fetchOutputDevices() throws -> [AudioOutputDevice] {
        devices
    }

    func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
        if let fetchDefaultError {
            throw fetchDefaultError
        }
        return defaultDevice
    }
}

@Suite("AudioOutputDevice Tests")
struct AudioOutputDeviceTests {
    @Test("AudioOutputDevice preserves backward-compatible defaults and supports Identifiable and Hashable")
    func outputDeviceDefaultsAndConformances() {
        let legacy = AudioOutputDevice(
            id: 10,
            uid: "legacy-out",
            name: "Legacy Output",
            sampleRate: 48_000
        )
        #expect(legacy.id == 10)
        #expect(legacy.outputChannelCount == 0)
        #expect(legacy.transportType == .other)
        #expect(!legacy.isDefault)

        let explicit = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: true
        )
        #expect(explicit.outputChannelCount == 2)
        #expect(explicit.isDefault)

        let set: Set<AudioOutputDevice> = [legacy, explicit, legacy]
        #expect(set.count == 2)
        #expect(set.contains(explicit))
    }

    @Test("CoreAudioHAL.buildOutputDevice validates channel count and populates fields")
    func buildOutputDeviceValidation() throws {
        #expect(throws: AudioCaptureError.self) {
            _ = try CoreAudioHAL.buildOutputDevice(
                id: 1,
                isDefault: false,
                outputChannels: 0,
                uidProvider: { "zero-ch" },
                name: "Input Only",
                sampleRate: 48_000,
                transportType: kAudioDeviceTransportTypeUSB
            )
        }

        let built = try CoreAudioHAL.buildOutputDevice(
            id: 42,
            isDefault: true,
            outputChannels: 2,
            uidProvider: { "usb-dac-uid" },
            name: "USB DAC",
            sampleRate: nil,
            transportType: kAudioDeviceTransportTypeUSB
        )
        #expect(built.id == 42)
        #expect(built.uid == "usb-dac-uid")
        #expect(built.name == "USB DAC")
        #expect(built.outputChannelCount == 2)
        #expect(built.sampleRate == 0)
        #expect(built.transportType == .usb)
        #expect(built.isDefault)
    }

    @Test("Filters out input-only, dead, missing-UID, and internal Phaslit aggregate devices")
    func filtersIneligibleOutputDevices() {
        let descriptors: [RawAudioOutputDeviceDescriptor] = [
            RawAudioOutputDeviceDescriptor(
                id: 1,
                uid: "BuiltInMic",
                name: "MacBook Pro Microphone",
                outputChannelCount: 0,
                sampleRate: 48_000,
                transportType: .builtIn,
                isAlive: true
            ),
            RawAudioOutputDeviceDescriptor(
                id: 2,
                uid: "DisconnectedDAC",
                name: "Disconnected DAC",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb,
                isAlive: false
            ),
            RawAudioOutputDeviceDescriptor(
                id: 3,
                uid: "  ",
                name: "Missing UID Device",
                outputChannelCount: 2,
                sampleRate: 44_100,
                transportType: .usb,
                isAlive: true
            ),
            RawAudioOutputDeviceDescriptor(
                id: 4,
                uid: "io.github.shota-kamezawa.phaslit.aggregate.1234",
                name: "Phaslit Aggregate Device",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate,
                isAlive: true
            ),
            RawAudioOutputDeviceDescriptor(
                id: 5,
                uid: "USB-DAC-2i2",
                name: "USB Audio Interface",
                outputChannelCount: 4,
                sampleRate: 48_000,
                transportType: .usb,
                isAlive: true
            ),
            RawAudioOutputDeviceDescriptor(
                id: 6,
                uid: "BuiltInSpeakerDevice",
                name: "MacBook Pro Speakers",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .builtIn,
                isAlive: true
            ),
        ]

        let devices = AudioOutputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: 5
        )

        #expect(devices.map(\.id) == [5, 6])
        #expect(devices[0].isDefault)
        #expect(devices[0].outputChannelCount == 4)
        #expect(devices[0].transportType == .usb)
        #expect(!devices[1].isDefault)
        #expect(devices[1].outputChannelCount == 2)
        #expect(devices[1].transportType.isBuiltIn)
    }

    @Test("Sorts default output device first, then case-insensitively by name, UID, and ID")
    func sortsOutputDevicesDeterministically() {
        let descriptors: [RawAudioOutputDeviceDescriptor] = [
            RawAudioOutputDeviceDescriptor(
                id: 10,
                uid: "uid-z",
                name: "Zeta DAC",
                outputChannelCount: 4,
                sampleRate: 96_000,
                transportType: .usb
            ),
            RawAudioOutputDeviceDescriptor(
                id: 11,
                uid: "uid-b",
                name: "beta Headphones",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .bluetooth
            ),
            RawAudioOutputDeviceDescriptor(
                id: 12,
                uid: "uid-a",
                name: "Beta Headphones",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb
            ),
            RawAudioOutputDeviceDescriptor(
                id: 13,
                uid: "uid-alpha",
                name: "Alpha Speakers",
                outputChannelCount: 2,
                sampleRate: 44_100,
                transportType: .builtIn
            ),
        ]

        let devices = AudioOutputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: 10
        )

        #expect(devices.map(\.id) == [10, 13, 12, 11])
        #expect(devices.first?.isDefault == true)
        #expect(devices.dropFirst().allSatisfy { !$0.isDefault })
    }

    @Test("Sorts identical name and UID entries deterministically by AudioDeviceID")
    func sortsIdenticalNameAndUIDByID() {
        let descriptors: [RawAudioOutputDeviceDescriptor] = [
            RawAudioOutputDeviceDescriptor(
                id: 50,
                uid: "same-uid",
                name: "Duplicate Speakers",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb
            ),
            RawAudioOutputDeviceDescriptor(
                id: 25,
                uid: "same-uid",
                name: "Duplicate Speakers",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb
            ),
        ]

        let devices = AudioOutputDeviceCatalog.buildDeviceList(from: descriptors, defaultDeviceID: nil)
        #expect(devices.map(\.id) == [25, 50])
    }

    @Test("Normalizes blank device names and negative sample rates")
    func normalizesFallbackNameAndSampleRate() {
        let descriptors: [RawAudioOutputDeviceDescriptor] = [
            RawAudioOutputDeviceDescriptor(
                id: 20,
                uid: "  uid-blank  ",
                name: "   ",
                outputChannelCount: 2,
                sampleRate: -48_000,
                transportType: .other
            )
        ]

        let devices = AudioOutputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: nil,
            excludingUIDPrefixes: []
        )

        #expect(devices.count == 1)
        #expect(devices[0].uid == "uid-blank")
        #expect(devices[0].name == "Unknown Output Device")
        #expect(devices[0].sampleRate == 0)
        #expect(!devices[0].isDefault)
    }

    @Test("fetchDefaultOutputDevice maps noDefaultOutputDevice to nil and rethrows other errors")
    func fetchDefaultOutputDeviceErrorContract() throws {
        let expected = AudioOutputDevice(
            id: 77,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: true
        )
        let resolved = try AudioOutputDeviceCatalog.fetchDefaultOutputDevice(provider: { expected })
        #expect(resolved == expected)

        let missing = try AudioOutputDeviceCatalog.fetchDefaultOutputDevice(provider: {
            throw AudioCaptureError.noDefaultOutputDevice
        })
        #expect(missing == nil)

        #expect(throws: AudioCaptureError.noDefaultInputDevice) {
            _ = try AudioOutputDeviceCatalog.fetchDefaultOutputDevice(provider: {
                throw AudioCaptureError.noDefaultInputDevice
            })
        }
    }

    @Test("Observer registers, dispatches, and cleanly removes device list and default output listeners")
    func observerLifecycleAndEventDispatch() {
        let backend = MockOutputHALPropertyListenerBackend()
        let recorder = OutputEventRecorder()

        let observer = CoreAudioOutputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        observer.start()
        observer.start()

        #expect(
            backend.addedSelectors
                == [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]
        )
        #expect(backend.activeCount == 2)

        backend.fire(selector: kAudioHardwarePropertyDevices)
        backend.fire(selector: kAudioHardwarePropertyDefaultOutputDevice)
        #expect(recorder.events == [.deviceListChanged, .defaultOutputDeviceChanged])

        observer.stop()
        observer.stop()

        #expect(backend.activeCount == 0)
        #expect(
            backend.removedSelectors
                == [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]
        )

        backend.fire(selector: kAudioHardwarePropertyDevices)
        #expect(recorder.events == [.deviceListChanged, .defaultOutputDeviceChanged])
    }

    @Test("Observer automatically unregisters listeners on deinit")
    func observerReleasesListenersOnDeinit() {
        let backend = MockOutputHALPropertyListenerBackend()
        do {
            let observer = CoreAudioOutputDeviceObserver(backend: backend) { _ in }
            observer.start()
            #expect(backend.activeCount == 2)
        }
        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors.count == 2)
    }

    @Test("Observer tolerates partial listener registration failure and cleans up registered ones")
    func observerHandlesPartialRegistrationFailure() {
        let backend = MockOutputHALPropertyListenerBackend(
            failingSelectors: [kAudioHardwarePropertyDefaultOutputDevice]
        )
        let recorder = OutputEventRecorder()

        let observer = CoreAudioOutputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        observer.start()
        #expect(backend.activeCount == 1)

        backend.fire(selector: kAudioHardwarePropertyDevices)
        backend.fire(selector: kAudioHardwarePropertyDefaultOutputDevice)
        #expect(recorder.events == [.deviceListChanged])

        observer.stop()
        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors == [kAudioHardwarePropertyDevices])
    }

    @Test("Observer rolls back listeners when stop races with start and suppresses late callbacks")
    func observerStopRaceRollbackAndLateCallbackSuppression() {
        let backend = MockOutputHALPropertyListenerBackend()
        let recorder = OutputEventRecorder()
        let observer = CoreAudioOutputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        backend.onAddListener = { count in
            if count == 1 {
                observer.stop()
            }
        }
        observer.start()

        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors.count == 2)

        let lateBackend = MockOutputHALPropertyListenerBackend()
        let lateRecorder = OutputEventRecorder()
        let lateObserver = CoreAudioOutputDeviceObserver(backend: lateBackend) { event in
            lateRecorder.append(event)
        }
        lateObserver.start()
        let captured = lateBackend.capturedHandler(selector: kAudioHardwarePropertyDevices)
        lateObserver.stop()
        captured?()
        #expect(lateRecorder.events.isEmpty)
    }

    struct SelectionNormalizationCase: Sendable, CustomTestStringConvertible {
        let label: String
        let rawUID: String?
        let expectedSelection: AudioOutputDeviceSelection
        let expectedIsSystemDefault: Bool
        let expectedUID: String?

        var testDescription: String { label }
    }

    @Test(
        "AudioOutputDeviceSelection normalizes raw UIDs and exposes convenience accessors",
        arguments: [
            SelectionNormalizationCase(
                label: "nil -> systemDefault",
                rawUID: nil,
                expectedSelection: .systemDefault,
                expectedIsSystemDefault: true,
                expectedUID: nil
            ),
            SelectionNormalizationCase(
                label: "whitespace -> systemDefault",
                rawUID: "   \n ",
                expectedSelection: .systemDefault,
                expectedIsSystemDefault: true,
                expectedUID: nil
            ),
            SelectionNormalizationCase(
                label: "padded UID -> trimmed device selection",
                rawUID: "  usb-dac-uid  ",
                expectedSelection: .device(uid: "usb-dac-uid"),
                expectedIsSystemDefault: false,
                expectedUID: "usb-dac-uid"
            ),
        ]
    )
    func selectionNormalizationAndAccessors(testCase: SelectionNormalizationCase) {
        // When
        let selection = AudioOutputDeviceSelection(deviceUID: testCase.rawUID)

        // Then
        #expect(selection == testCase.expectedSelection)
        #expect(selection.isSystemDefault == testCase.expectedIsSystemDefault)
        #expect(selection.deviceUID == testCase.expectedUID)
    }

    @Test("AudioOutputDeviceSelection supports Hashable deduplication")
    func selectionHashableDeduplication() {
        let selectionSet: Set<AudioOutputDeviceSelection> = [
            AudioOutputDeviceSelection(deviceUID: nil),
            AudioOutputDeviceSelection(deviceUID: "   \n "),
            AudioOutputDeviceSelection(deviceUID: "  usb-dac-uid  "),
            .device(uid: "usb-dac-uid"),
        ]
        #expect(selectionSet.count == 2)
        #expect(selectionSet.contains(.systemDefault))
        #expect(selectionSet.contains(.device(uid: "usb-dac-uid")))
    }

    @Test("Resolves system default and explicit output devices without fallback when available")
    func resolvesAvailableOutputDevices() throws {
        let speakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let dac = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )

        let defaultResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .systemDefault,
            in: [speakers, dac]
        )
        #expect(defaultResolution.device == speakers)
        #expect(!defaultResolution.didFallbackToSystemDefault)
        #expect(defaultResolution.unavailableDeviceUID == nil)

        let explicitResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "usb-dac"),
            in: [speakers, dac]
        )
        #expect(explicitResolution.device == dac)
        #expect(!explicitResolution.didFallbackToSystemDefault)
        #expect(explicitResolution.unavailableDeviceUID == nil)
    }

    struct UnavailableFallbackCase: Sendable, CustomTestStringConvertible {
        let label: String
        let selection: AudioOutputDeviceSelection
        let deadDeviceID: AudioDeviceID?
        let expectedFallback: Bool
        let expectedUnavailableUID: String?

        var testDescription: String { label }
    }

    @Test(
        "Falls back to system default when explicit UID is missing, blank, or not alive",
        arguments: [
            UnavailableFallbackCase(
                label: "missing UID falls back with unavailable UID",
                selection: .device(uid: "removed-headphones"),
                deadDeviceID: nil,
                expectedFallback: true,
                expectedUnavailableUID: "removed-headphones"
            ),
            UnavailableFallbackCase(
                label: "dead explicit device falls back with unavailable UID",
                selection: .device(uid: "usb-dac"),
                deadDeviceID: 20,
                expectedFallback: true,
                expectedUnavailableUID: "usb-dac"
            ),
            UnavailableFallbackCase(
                label: "blank UID falls back to system default with nil unavailable UID",
                selection: .device(uid: "   "),
                deadDeviceID: nil,
                expectedFallback: true,
                expectedUnavailableUID: nil
            ),
        ]
    )
    func fallsBackToSystemDefaultWhenExplicitDeviceUnavailable(testCase: UnavailableFallbackCase) throws {
        // Given
        let speakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let dac = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )

        // When
        let resolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: testCase.selection,
            in: [speakers, dac],
            isAlive: { id in id != testCase.deadDeviceID }
        )

        // Then
        #expect(resolution.device == speakers)
        #expect(resolution.didFallbackToSystemDefault == testCase.expectedFallback)
        #expect(resolution.unavailableDeviceUID == testCase.expectedUnavailableUID)
    }

    @Test("Throws noDefaultOutputDevice when no alive default output device exists")
    func throwsWhenDefaultOutputDeviceIsUnavailable() {
        let nonDefaultDAC = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let deadDefault = AudioOutputDevice(
            id: 10,
            uid: "dead-speakers",
            name: "Dead Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )

        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .systemDefault,
                in: [nonDefaultDAC]
            )
        }

        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .device(uid: "missing-uid"),
                in: [nonDefaultDAC]
            )
        }

        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .systemDefault,
                in: [deadDefault],
                isAlive: { _ in false }
            )
        }
    }

    @Test("Resolves output device through AudioOutputDeviceCataloging for normal, fallback, and missing default cases")
    func resolvesOutputDeviceThroughCatalog() throws {
        let speakers = AudioOutputDevice(
            id: 10,
            uid: "builtin-speakers",
            name: "MacBook Pro Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let dac = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )

        let catalog = MockOutputDeviceCatalog(devices: [speakers, dac], defaultDevice: speakers)

        let defaultResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .systemDefault,
            using: catalog
        )
        #expect(defaultResolution == AudioOutputDeviceResolution(device: speakers))

        let explicitResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "usb-dac"),
            using: catalog
        )
        #expect(explicitResolution == AudioOutputDeviceResolution(device: dac))

        let fallbackResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "disconnected-bt"),
            using: catalog
        )
        #expect(
            fallbackResolution
                == AudioOutputDeviceResolution(
                    device: speakers,
                    didFallbackToSystemDefault: true,
                    unavailableDeviceUID: "disconnected-bt"
                )
        )

        let emptyCatalog = MockOutputDeviceCatalog(devices: [], defaultDevice: nil)
        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .systemDefault,
                using: emptyCatalog
            )
        }
        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .device(uid: "usb-dac"),
                using: emptyCatalog
            )
        }
    }

    @Test("Catalog resolution skips default lookup when explicit device matches and handles dead defaults")
    func catalogResolutionEdgeCases() throws {
        let deadSpeakers = AudioOutputDevice(
            id: 10,
            uid: "dead-speakers",
            name: "Dead Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )
        let dac = AudioOutputDevice(
            id: 20,
            uid: "usb-dac",
            name: "USB DAC",
            outputChannelCount: 2,
            sampleRate: 96_000,
            transportType: .usb,
            isDefault: false
        )
        let fallbackSpeakers = AudioOutputDevice(
            id: 30,
            uid: "fallback-speakers",
            name: "Fallback Speakers",
            outputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .builtIn,
            isDefault: true
        )

        // When no listed device is marked default, explicit match must not call fetchDefaultOutputDevice().
        let throwingDefaultCatalog = MockOutputDeviceCatalog(
            devices: [dac],
            defaultDevice: nil,
            fetchDefaultError: AudioCaptureError.unexpected(description: "should not fetch default")
        )
        let explicitResolution = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "usb-dac"),
            using: throwingDefaultCatalog
        )
        #expect(explicitResolution == AudioOutputDeviceResolution(device: dac))

        // When listed default is absent, fallback queries fetchDefaultOutputDevice().
        let unlistedDefaultCatalog = MockOutputDeviceCatalog(
            devices: [dac],
            defaultDevice: fallbackSpeakers
        )
        let fallbackFromUnlisted = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "missing-uid"),
            using: unlistedDefaultCatalog
        )
        #expect(
            fallbackFromUnlisted
                == AudioOutputDeviceResolution(
                    device: fallbackSpeakers,
                    didFallbackToSystemDefault: true,
                    unavailableDeviceUID: "missing-uid"
                )
        )

        // When listed default is not alive, fallback queries fetchDefaultOutputDevice().
        let deadListedDefaultCatalog = MockOutputDeviceCatalog(
            devices: [deadSpeakers, dac],
            defaultDevice: fallbackSpeakers
        )
        let fallbackFromDeadDefault = try AudioOutputDeviceCatalog.resolveOutputDevice(
            for: .device(uid: "missing-uid"),
            using: deadListedDefaultCatalog,
            isAlive: { $0 != deadSpeakers.id }
        )
        #expect(
            fallbackFromDeadDefault
                == AudioOutputDeviceResolution(
                    device: fallbackSpeakers,
                    didFallbackToSystemDefault: true,
                    unavailableDeviceUID: "missing-uid"
                )
        )

        // When .systemDefault returns a dead device, throws noDefaultOutputDevice.
        let deadSystemDefaultCatalog = MockOutputDeviceCatalog(
            devices: [deadSpeakers],
            defaultDevice: deadSpeakers
        )
        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioOutputDeviceCatalog.resolveOutputDevice(
                for: .systemDefault,
                using: deadSystemDefaultCatalog,
                isAlive: { _ in false }
            )
        }
    }

    @Test("Excludes CADefaultDeviceAggregate and hidden devices while keeping user aggregate devices")
    func excludesSystemDefaultAggregateAndHiddenDevices() {
        let descriptors: [RawAudioOutputDeviceDescriptor] = [
            RawAudioOutputDeviceDescriptor(
                id: 1,
                uid: "builtin-speakers",
                name: "MacBook Pro Speakers",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .builtIn
            ),
            RawAudioOutputDeviceDescriptor(
                id: 2,
                uid: "CADefaultDeviceAggregate-12345-0",
                name: "Default Output",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate
            ),
            RawAudioOutputDeviceDescriptor(
                id: 3,
                uid: "system-default-alt-uid",
                name: "CADefaultDeviceAggregate-12345-1",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate
            ),
            RawAudioOutputDeviceDescriptor(
                id: 4,
                uid: "hidden-device-uid",
                name: "Hidden Output",
                outputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .virtual,
                isHidden: true
            ),
            RawAudioOutputDeviceDescriptor(
                id: 5,
                uid: "user-aggregate",
                name: "My Aggregate",
                outputChannelCount: 4,
                sampleRate: 48_000,
                transportType: .aggregate,
                isHidden: false
            ),
        ]

        let list = AudioOutputDeviceCatalog.buildDeviceList(from: descriptors, defaultDeviceID: 1)
        #expect(list.map(\.uid) == ["builtin-speakers", "user-aggregate"])
    }
}
