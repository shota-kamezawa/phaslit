import CoreAudio
import Foundation
import PhaslitLocalization
import Testing

@testable import PhaslitCoreAudioHAL

private final class MockHALPropertyListenerBackend: HALPropertyListenerBackend, @unchecked Sendable {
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

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AudioInputDeviceChangeEvent] = []

    func append(_ event: AudioInputDeviceChangeEvent) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(event)
    }

    var events: [AudioInputDeviceChangeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

@Suite("AudioInputDevice Tests")
struct AudioInputDeviceTests {
    struct TransportTypeCase: Sendable, CustomTestStringConvertible {
        let label: String
        let rawTransportType: UInt32?
        let expected: AudioDeviceTransportType
        let expectedIsBuiltIn: Bool

        var testDescription: String { label }
    }

    @Test(
        "Maps Core Audio transport types accurately including built-in detection",
        arguments: [
            TransportTypeCase(
                label: "builtIn", rawTransportType: kAudioDeviceTransportTypeBuiltIn, expected: .builtIn,
                expectedIsBuiltIn: true),
            TransportTypeCase(
                label: "usb", rawTransportType: kAudioDeviceTransportTypeUSB, expected: .usb, expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "bluetooth", rawTransportType: kAudioDeviceTransportTypeBluetooth, expected: .bluetooth,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "bluetoothLE", rawTransportType: kAudioDeviceTransportTypeBluetoothLE, expected: .bluetooth,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "thunderbolt", rawTransportType: kAudioDeviceTransportTypeThunderbolt, expected: .thunderbolt,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "virtual", rawTransportType: kAudioDeviceTransportTypeVirtual, expected: .virtual,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "aggregate", rawTransportType: kAudioDeviceTransportTypeAggregate, expected: .aggregate,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "continuityWired", rawTransportType: kAudioDeviceTransportTypeContinuityCaptureWired,
                expected: .continuity, expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "continuityWireless", rawTransportType: kAudioDeviceTransportTypeContinuityCaptureWireless,
                expected: .continuity, expectedIsBuiltIn: false),
            TransportTypeCase(label: "nil -> other", rawTransportType: nil, expected: .other, expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "unknown -> other", rawTransportType: kAudioDeviceTransportTypeUnknown, expected: .other,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "fireWire", rawTransportType: kAudioDeviceTransportTypeFireWire, expected: .fireWire,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "pci", rawTransportType: kAudioDeviceTransportTypePCI, expected: .pci, expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "hdmi", rawTransportType: kAudioDeviceTransportTypeHDMI, expected: .hdmi,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "displayPort", rawTransportType: kAudioDeviceTransportTypeDisplayPort, expected: .displayPort,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "airPlay", rawTransportType: kAudioDeviceTransportTypeAirPlay, expected: .airPlay,
                expectedIsBuiltIn: false),
            TransportTypeCase(
                label: "avb", rawTransportType: kAudioDeviceTransportTypeAVB, expected: .avb, expectedIsBuiltIn: false),
        ]
    )
    func mapsTransportTypes(testCase: TransportTypeCase) {
        // When
        let actual = AudioDeviceTransportType(rawTransportType: testCase.rawTransportType)

        // Then
        #expect(actual == testCase.expected)
        #expect(actual.isBuiltIn == testCase.expectedIsBuiltIn)
    }

    @Test("Filters out output-only, dead, missing-UID, and internal Phaslit aggregate devices")
    func filtersIneligibleInputDevices() {
        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 1,
                uid: "BuiltInSpeaker",
                name: "MacBook Pro Speakers",
                inputChannelCount: 0,
                sampleRate: 48_000,
                transportType: .builtIn,
                isAlive: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 2,
                uid: "DisconnectedUSB",
                name: "Disconnected Interface",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb,
                isAlive: false
            ),
            RawAudioInputDeviceDescriptor(
                id: 3,
                uid: "  ",
                name: "Missing UID Device",
                inputChannelCount: 1,
                sampleRate: 44_100,
                transportType: .usb,
                isAlive: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 4,
                uid: "io.github.shota-kamezawa.phaslit.aggregate.1234",
                name: "Phaslit Aggregate Device",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate,
                isAlive: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 5,
                uid: "USB-Audio-Interface-2i2",
                name: "USB Audio Interface",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb,
                isAlive: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 6,
                uid: "BuiltInMicrophoneDevice",
                name: "MacBook Pro Microphone",
                inputChannelCount: 1,
                sampleRate: 48_000,
                transportType: .builtIn,
                isAlive: true
            ),
        ]

        let devices = AudioInputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: 5
        )

        #expect(devices.map(\.id) == [5, 6])
        #expect(devices[0].isDefault)
        #expect(devices[0].inputChannelCount == 2)
        #expect(devices[0].transportType == .usb)
        #expect(!devices[1].isDefault)
        #expect(devices[1].inputChannelCount == 1)
        #expect(devices[1].transportType.isBuiltIn)
    }

    @Test("Sorts default input device first, then case-insensitively by name, UID, and ID")
    func sortsInputDevicesDeterministically() {
        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 10,
                uid: "uid-z",
                name: "Zeta Interface",
                inputChannelCount: 4,
                sampleRate: 96_000,
                transportType: .usb
            ),
            RawAudioInputDeviceDescriptor(
                id: 11,
                uid: "uid-b",
                name: "beta Mic",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb
            ),
            RawAudioInputDeviceDescriptor(
                id: 12,
                uid: "uid-a",
                name: "Beta Mic",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb
            ),
            RawAudioInputDeviceDescriptor(
                id: 13,
                uid: "uid-alpha",
                name: "Alpha Mic",
                inputChannelCount: 1,
                sampleRate: 44_100,
                transportType: .builtIn
            ),
        ]

        let devices = AudioInputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: 10
        )

        #expect(devices.map(\.id) == [10, 13, 12, 11])
        #expect(devices.first?.isDefault == true)
        #expect(devices.dropFirst().allSatisfy { !$0.isDefault })
    }

    @Test("Normalizes blank device names and negative sample rates")
    func normalizesFallbackNameAndSampleRate() {
        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 20,
                uid: "  uid-blank  ",
                name: "   ",
                inputChannelCount: 2,
                sampleRate: -48_000,
                transportType: .other
            )
        ]

        let devices = AudioInputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: nil,
            excludingUIDPrefixes: []
        )

        #expect(devices.count == 1)
        #expect(devices[0].uid == "uid-blank")
        #expect(devices[0].name == "Unknown Input Device")
        #expect(devices[0].sampleRate == 0)
        #expect(!devices[0].isDefault)
    }

    @Test("Observer registers, dispatches, and cleanly removes device list and default input listeners")
    func observerLifecycleAndEventDispatch() {
        let backend = MockHALPropertyListenerBackend()
        let recorder = EventRecorder()

        let observer = CoreAudioInputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        observer.start()
        observer.start()  // Idempotent: must not double-register listeners.

        #expect(
            backend.addedSelectors
                == [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
        )
        #expect(backend.activeCount == 2)

        backend.fire(selector: kAudioHardwarePropertyDevices)
        backend.fire(selector: kAudioHardwarePropertyDefaultInputDevice)
        #expect(recorder.events == [.deviceListChanged, .defaultInputDeviceChanged])

        observer.stop()
        observer.stop()  // Idempotent: must not double-remove listeners.

        #expect(backend.activeCount == 0)
        #expect(
            backend.removedSelectors
                == [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
        )

        // Firing after stop should not emit further events.
        backend.fire(selector: kAudioHardwarePropertyDevices)
        #expect(recorder.events == [.deviceListChanged, .defaultInputDeviceChanged])
    }

    @Test("Observer automatically unregisters listeners on deinit")
    func observerReleasesListenersOnDeinit() {
        let backend = MockHALPropertyListenerBackend()
        do {
            let observer = CoreAudioInputDeviceObserver(backend: backend) { _ in }
            observer.start()
            #expect(backend.activeCount == 2)
        }
        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors.count == 2)
    }

    @Test("Observer tolerates partial listener registration failure and cleans up registered ones")
    func observerHandlesPartialRegistrationFailure() {
        let backend = MockHALPropertyListenerBackend(
            failingSelectors: [kAudioHardwarePropertyDefaultInputDevice]
        )
        let recorder = EventRecorder()

        let observer = CoreAudioInputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        observer.start()
        #expect(backend.activeCount == 1)

        backend.fire(selector: kAudioHardwarePropertyDevices)
        backend.fire(selector: kAudioHardwarePropertyDefaultInputDevice)
        #expect(recorder.events == [.deviceListChanged])

        observer.stop()
        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors == [kAudioHardwarePropertyDevices])
    }

    @Test("AudioCaptureError.noDefaultInputDevice exposes user-facing description and retry policy")
    func noDefaultInputDeviceErrorMetadata() {
        let error = AudioCaptureError.noDefaultInputDevice
        #expect(error.isRetryableOnReconfiguration)
        #expect(!error.isLikelyPermissionError)
        PhaslitL10n.withLanguage(.en) {
            #expect(error.errorDescription?.contains("input device") == true)
            #expect(error.errorDescription != AudioCaptureError.noDefaultOutputDevice.errorDescription)
            #expect(error.recoverySuggestion?.isEmpty == false)
        }
        PhaslitL10n.withLanguage(.ja) {
            #expect(error.errorDescription?.contains("入力デバイス") == true)
            #expect(error.errorDescription != AudioCaptureError.noDefaultOutputDevice.errorDescription)
            #expect(error.recoverySuggestion?.isEmpty == false)
        }
    }

    @Test("AudioOutputDevice preserves backward-compatible default transportType and exposes builtIn hint")
    func outputDeviceTransportTypeDefaultsAndClassification() {
        let defaultOutput = AudioOutputDevice(
            id: 1,
            uid: "legacy-out",
            name: "Legacy Output",
            sampleRate: 48_000
        )
        #expect(defaultOutput.transportType == .other)
        #expect(!defaultOutput.transportType.isBuiltIn)

        let builtInOutput = AudioOutputDevice(
            id: 2,
            uid: "builtin-speakers",
            name: "MacBook Pro Speakers",
            sampleRate: 48_000,
            transportType: .builtIn
        )
        #expect(builtInOutput.transportType == .builtIn)
        #expect(builtInOutput.transportType.isBuiltIn)

        let usbOutput = AudioOutputDevice(
            id: 3,
            uid: "usb-dac",
            name: "USB DAC",
            sampleRate: 96_000,
            transportType: .usb
        )
        #expect(usbOutput.transportType == .usb)
        #expect(!usbOutput.transportType.isBuiltIn)
    }

    @Test("Sorts identical name and UID entries deterministically by AudioDeviceID")
    func sortsIdenticalNameAndUIDByID() {
        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 50,
                uid: "same-uid",
                name: "Duplicate Mic",
                inputChannelCount: 1,
                sampleRate: 48_000,
                transportType: .usb
            ),
            RawAudioInputDeviceDescriptor(
                id: 25,
                uid: "same-uid",
                name: "Duplicate Mic",
                inputChannelCount: 1,
                sampleRate: 48_000,
                transportType: .usb
            ),
        ]

        let devices = AudioInputDeviceCatalog.buildDeviceList(from: descriptors, defaultDeviceID: nil)
        #expect(devices.map(\.id) == [25, 50])
    }

    @Test("fetchDefaultInputDevice maps noDefaultInputDevice to nil and rethrows other errors")
    func fetchDefaultInputDeviceErrorContract() throws {
        let expected = AudioInputDevice(
            id: 77,
            uid: "usb-mic",
            name: "USB Mic",
            inputChannelCount: 2,
            sampleRate: 48_000,
            transportType: .usb,
            isDefault: true
        )
        let resolved = try AudioInputDeviceCatalog.fetchDefaultInputDevice(provider: { expected })
        #expect(resolved == expected)

        let missing = try AudioInputDeviceCatalog.fetchDefaultInputDevice(provider: {
            throw AudioCaptureError.noDefaultInputDevice
        })
        #expect(missing == nil)

        #expect(throws: AudioCaptureError.noDefaultOutputDevice) {
            _ = try AudioInputDeviceCatalog.fetchDefaultInputDevice(provider: {
                throw AudioCaptureError.noDefaultOutputDevice
            })
        }
    }

    @Test("Observer rolls back listeners when stop races with start and suppresses late callbacks")
    func observerStopRaceRollbackAndLateCallbackSuppression() {
        let backend = MockHALPropertyListenerBackend()
        let recorder = EventRecorder()
        let observer = CoreAudioInputDeviceObserver(backend: backend) { event in
            recorder.append(event)
        }

        // Trigger stop() while start() is mid-way through registering listeners.
        backend.onAddListener = { count in
            if count == 1 {
                observer.stop()
            }
        }
        observer.start()

        #expect(backend.activeCount == 0)
        #expect(backend.removedSelectors.count == 2)

        // Verify late callback suppression after normal start -> stop.
        let lateBackend = MockHALPropertyListenerBackend()
        let lateRecorder = EventRecorder()
        let lateObserver = CoreAudioInputDeviceObserver(backend: lateBackend) { event in
            lateRecorder.append(event)
        }
        lateObserver.start()
        let captured = lateBackend.capturedHandler(selector: kAudioHardwarePropertyDevices)
        lateObserver.stop()
        captured?()
        #expect(lateRecorder.events.isEmpty)
    }

    @Test("Excludes CADefaultDeviceAggregate and hidden devices while keeping user aggregate devices")
    func excludesSystemDefaultAggregateAndHiddenDevices() {
        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 1,
                uid: "builtin-mic",
                name: "MacBook Pro Mic",
                inputChannelCount: 1,
                sampleRate: 48_000,
                transportType: .builtIn
            ),
            RawAudioInputDeviceDescriptor(
                id: 2,
                uid: "CADefaultDeviceAggregate-12345-0",
                name: "Default Input",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate
            ),
            RawAudioInputDeviceDescriptor(
                id: 3,
                uid: "system-default-alt-uid",
                name: "CADefaultDeviceAggregate-12345-1",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate
            ),
            RawAudioInputDeviceDescriptor(
                id: 4,
                uid: "hidden-device-uid",
                name: "Hidden Input",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .virtual,
                isHidden: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 5,
                uid: "user-aggregate",
                name: "My Aggregate",
                inputChannelCount: 4,
                sampleRate: 48_000,
                transportType: .aggregate,
                isHidden: false
            ),
        ]

        let list = AudioInputDeviceCatalog.buildDeviceList(from: descriptors, defaultDeviceID: 1)
        #expect(list.map(\.uid) == ["builtin-mic", "user-aggregate"])
    }
}
