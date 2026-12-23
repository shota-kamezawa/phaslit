import CoreAudio
import Foundation

/// High-level hardware transport classification derived from `kAudioDevicePropertyTransportType`.
package enum AudioDeviceTransportType: String, Equatable, Hashable, Sendable {
    case builtIn
    case usb
    case bluetooth
    case thunderbolt
    case fireWire
    case pci
    case hdmi
    case displayPort
    case virtual
    case aggregate
    case continuity
    case airPlay
    case avb
    case other

    /// Maps a Core Audio `kAudioDevicePropertyTransportType` value to `AudioDeviceTransportType`.
    package init(rawTransportType: UInt32?) {
        guard let rawTransportType else {
            self = .other
            return
        }
        switch rawTransportType {
        case kAudioDeviceTransportTypeBuiltIn:
            self = .builtIn
        case kAudioDeviceTransportTypeUSB:
            self = .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            self = .bluetooth
        case kAudioDeviceTransportTypeThunderbolt:
            self = .thunderbolt
        case kAudioDeviceTransportTypeFireWire:
            self = .fireWire
        case kAudioDeviceTransportTypePCI:
            self = .pci
        case kAudioDeviceTransportTypeHDMI:
            self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort:
            self = .displayPort
        case kAudioDeviceTransportTypeVirtual:
            self = .virtual
        case kAudioDeviceTransportTypeAggregate:
            self = .aggregate
        case kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeContinuityCaptureWireless:
            self = .continuity
        case kAudioDeviceTransportTypeAirPlay:
            self = .airPlay
        case kAudioDeviceTransportTypeAVB:
            self = .avb
        default:
            self = .other
        }
    }

    /// Returns `true` when the device is built into the Mac (useful for acoustic feedback risk hints).
    package var isBuiltIn: Bool {
        self == .builtIn
    }
}

/// Metadata describing an audio input device eligible for hardware input monitoring.
package struct AudioInputDevice: Identifiable, Hashable, Sendable {
    package let id: AudioDeviceID
    package let uid: String
    package let name: String
    package let inputChannelCount: Int
    package let sampleRate: Double
    package let transportType: AudioDeviceTransportType
    package let isDefault: Bool

    package init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        inputChannelCount: Int,
        sampleRate: Double = 0,
        transportType: AudioDeviceTransportType = .other,
        isDefault: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannelCount = inputChannelCount
        self.sampleRate = sampleRate
        self.transportType = transportType
        self.isDefault = isDefault
    }
}

/// Raw metadata gathered for a Core Audio device before filtering and sorting into `AudioInputDevice`s.
package struct RawAudioInputDeviceDescriptor: Equatable, Sendable {
    package let id: AudioDeviceID
    package let uid: String?
    package let name: String?
    package let inputChannelCount: Int
    package let sampleRate: Double
    package let transportType: AudioDeviceTransportType
    package let isAlive: Bool
    package let isHidden: Bool

    package init(
        id: AudioDeviceID,
        uid: String?,
        name: String?,
        inputChannelCount: Int,
        sampleRate: Double,
        transportType: AudioDeviceTransportType = .other,
        isAlive: Bool = true,
        isHidden: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannelCount = inputChannelCount
        self.sampleRate = sampleRate
        self.transportType = transportType
        self.isAlive = isAlive
        self.isHidden = isHidden
    }
}

/// Abstraction for querying available audio input devices (injectable for testing and `InputMonitorAudioEngine`).
package protocol AudioInputDeviceCataloging: Sendable {
    func fetchInputDevices() throws -> [AudioInputDevice]
    func fetchDefaultInputDevice() throws -> AudioInputDevice?
}

/// Discovers and filters Core Audio input devices.
package enum AudioInputDeviceCatalog {
    /// UID prefixes reserved for Phaslit-managed temporary private aggregate devices and Core Audio
    /// system-internal default aggregate devices, excluded from user lists.
    package static let defaultExcludedUIDPrefixes: [String] = [
        "io.github.shota-kamezawa.phaslit.",
        "CADefaultDeviceAggregate-",
    ]

    /// Display-name prefixes reserved for Core Audio system-internal aggregate devices, excluded from user lists.
    package static let defaultExcludedNamePrefixes: [String] = [
        "CADefaultDeviceAggregate-"
    ]

    /// Fetches all active Core Audio devices that provide at least one input channel.
    package static func fetchInputDevices(
        excludingUIDPrefixes: [String] = defaultExcludedUIDPrefixes
    ) throws -> [AudioInputDevice] {
        let deviceIDs = try CoreAudioHAL.allDeviceIDs()
        let defaultID = try? CoreAudioHAL.defaultInputDeviceID()
        var descriptors: [RawAudioInputDeviceDescriptor] = []
        descriptors.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            let inputChannels = CoreAudioHAL.inputChannelCount(for: deviceID)
            guard inputChannels > 0 else {
                continue
            }
            let uid = try? CoreAudioHAL.deviceUID(for: deviceID)
            let name = CoreAudioHAL.deviceName(for: deviceID, fallback: "")
            let sampleRate = CoreAudioHAL.nominalSampleRate(for: deviceID) ?? 0
            let transportType = AudioDeviceTransportType(
                rawTransportType: CoreAudioHAL.deviceTransportType(for: deviceID)
            )
            let isAlive = CoreAudioHAL.isDeviceAlive(deviceID)
            let isHidden = CoreAudioHAL.isDeviceHidden(deviceID)

            descriptors.append(
                RawAudioInputDeviceDescriptor(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    inputChannelCount: inputChannels,
                    sampleRate: sampleRate,
                    transportType: transportType,
                    isAlive: isAlive,
                    isHidden: isHidden
                )
            )
        }

        return buildDeviceList(
            from: descriptors,
            defaultDeviceID: defaultID,
            excludingUIDPrefixes: excludingUIDPrefixes
        )
    }

    /// Fetches the current default audio input device, returning `nil` if no default input device is configured.
    package static func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        try fetchDefaultInputDevice(provider: { try CoreAudioHAL.defaultInputDevice() })
    }

    internal static func fetchDefaultInputDevice(
        provider: () throws -> AudioInputDevice
    ) throws -> AudioInputDevice? {
        do {
            return try provider()
        } catch AudioCaptureError.noDefaultInputDevice {
            return nil
        }
    }

    /// Filters, normalizes, and deterministically sorts raw input device descriptors.
    ///
    /// - Excludes dead devices, devices with `inputChannelCount <= 0`, missing/empty UIDs, and
    ///   internal devices matching `excludingUIDPrefixes`.
    /// - Places the system default input device first, followed by remaining devices sorted
    ///   case-insensitively by name, then by UID and device ID.
    package static func buildDeviceList(
        from descriptors: [RawAudioInputDeviceDescriptor],
        defaultDeviceID: AudioDeviceID?,
        excludingUIDPrefixes: [String] = defaultExcludedUIDPrefixes
    ) -> [AudioInputDevice] {
        let filtered = descriptors.compactMap { descriptor -> AudioInputDevice? in
            guard descriptor.isAlive, !descriptor.isHidden, descriptor.inputChannelCount > 0 else {
                return nil
            }
            guard let rawUID = descriptor.uid?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawUID.isEmpty
            else {
                return nil
            }
            if excludingUIDPrefixes.contains(where: { !($0.isEmpty) && rawUID.hasPrefix($0) }) {
                return nil
            }
            let resolvedName = resolveDisplayName(for: descriptor)
            if defaultExcludedNamePrefixes.contains(where: { resolvedName.hasPrefix($0) }) {
                return nil
            }
            return AudioInputDevice(
                id: descriptor.id,
                uid: rawUID,
                name: resolvedName,
                inputChannelCount: descriptor.inputChannelCount,
                sampleRate: max(0, descriptor.sampleRate),
                transportType: descriptor.transportType,
                isDefault: defaultDeviceID != nil && descriptor.id == defaultDeviceID
            )
        }

        return filtered.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault && !rhs.isDefault
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.uid != rhs.uid {
                return lhs.uid < rhs.uid
            }
            return lhs.id < rhs.id
        }
    }

    private static func resolveDisplayName(for descriptor: RawAudioInputDeviceDescriptor) -> String {
        if let name = descriptor.name?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty
        {
            return name
        }
        return "Unknown Input Device"
    }
}

/// Live Core Audio HAL catalog implementation for production use.
package struct CoreAudioInputDeviceCatalog: AudioInputDeviceCataloging {
    package init() {}

    package func fetchInputDevices() throws -> [AudioInputDevice] {
        try AudioInputDeviceCatalog.fetchInputDevices()
    }

    package func fetchDefaultInputDevice() throws -> AudioInputDevice? {
        try AudioInputDeviceCatalog.fetchDefaultInputDevice()
    }
}

/// Notifications emitted when Core Audio input devices are plugged, unplugged, or re-selected as default.
package enum AudioInputDeviceChangeEvent: Equatable, Sendable {
    /// The HAL device list changed (`kAudioHardwarePropertyDevices`).
    case deviceListChanged
    /// The system default input device changed (`kAudioHardwarePropertyDefaultInputDevice`).
    case defaultInputDeviceChanged
}

/// Active handle that observes Core Audio input device list and default input device changes.
package protocol AudioInputDeviceObserving: AnyObject, Sendable {
    /// Starts observing HAL notifications. Must be idempotent.
    func start()
    /// Stops observing and releases all HAL property listeners. Must be idempotent.
    func stop()
}

/// Factory that creates an `AudioInputDeviceObserving` instance for a callback handler.
package protocol AudioInputDeviceObserverFactory: Sendable {
    func makeObserver(
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) -> any AudioInputDeviceObserving
}

/// No-op observer factory for tests that do not attach to live Core Audio HAL.
package final class NoOpAudioInputDeviceObserverFactory: AudioInputDeviceObserverFactory {
    package init() {}

    package func makeObserver(
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) -> any AudioInputDeviceObserving {
        NoOpAudioInputDeviceObserver()
    }
}

private final class NoOpAudioInputDeviceObserver: AudioInputDeviceObserving {
    func start() {}
    func stop() {}
}

/// Production factory creating live Core Audio HAL input device observers.
package final class CoreAudioInputDeviceObserverFactory: AudioInputDeviceObserverFactory {
    package init() {}

    package func makeObserver(
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) -> any AudioInputDeviceObserving {
        CoreAudioInputDeviceObserver(onEvent: onEvent)
    }
}

/// Package-internal abstraction over Core Audio HAL property listener registration for deterministic unit testing.
package protocol HALPropertyListenerBackend: Sendable {
    func addListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> HALPropertyListenerToken?

    func removeListener(_ token: HALPropertyListenerToken)
}

package struct HALPropertyListenerToken: @unchecked Sendable {
    package let id: UUID
    package let objectID: AudioObjectID
    package let address: AudioObjectPropertyAddress
    package let queue: DispatchQueue
    package let block: AudioObjectPropertyListenerBlock?

    package init(
        id: UUID,
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: AudioObjectPropertyListenerBlock?
    ) {
        self.id = id
        self.objectID = objectID
        self.address = address
        self.queue = queue
        self.block = block
    }
}

package struct LiveHALPropertyListenerBackend: HALPropertyListenerBackend {
    package init() {}

    package func addListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> HALPropertyListenerToken? {
        var mutableAddress = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &mutableAddress, queue, block)
        guard status == noErr else {
            return nil
        }
        return HALPropertyListenerToken(
            id: UUID(),
            objectID: objectID,
            address: address,
            queue: queue,
            block: block
        )
    }

    package func removeListener(_ token: HALPropertyListenerToken) {
        guard let block = token.block else {
            return
        }
        var mutableAddress = token.address
        AudioObjectRemovePropertyListenerBlock(token.objectID, &mutableAddress, token.queue, block)
    }
}

/// Observes Core Audio HAL device list changes (`kAudioHardwarePropertyDevices`) and
/// default input device changes (`kAudioHardwarePropertyDefaultInputDevice`).
package final class CoreAudioInputDeviceObserver: AudioInputDeviceObserving, @unchecked Sendable {
    private let queue: DispatchQueue
    private let onEvent: @Sendable (AudioInputDeviceChangeEvent) -> Void
    private let backend: any HALPropertyListenerBackend
    private let lock = NSLock()

    private var registeredTokens: [HALPropertyListenerToken] = []
    private var isObserving = false

    package init(
        queue: DispatchQueue = DispatchQueue(
            label: "io.github.shota-kamezawa.phaslit.input-device-observer"
        ),
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) {
        self.queue = queue
        self.onEvent = onEvent
        self.backend = LiveHALPropertyListenerBackend()
    }

    internal init(
        queue: DispatchQueue = DispatchQueue(
            label: "io.github.shota-kamezawa.phaslit.input-device-observer"
        ),
        backend: any HALPropertyListenerBackend,
        onEvent: @escaping @Sendable (AudioInputDeviceChangeEvent) -> Void
    ) {
        self.queue = queue
        self.backend = backend
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    package func start() {
        lock.lock()
        guard !isObserving else {
            lock.unlock()
            return
        }
        isObserving = true
        lock.unlock()

        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let registrations: [(AudioObjectPropertySelector, AudioInputDeviceChangeEvent)] = [
            (kAudioHardwarePropertyDevices, .deviceListChanged),
            (kAudioHardwarePropertyDefaultInputDevice, .defaultInputDeviceChanged),
        ]

        var tokens: [HALPropertyListenerToken] = []
        tokens.reserveCapacity(registrations.count)

        for (selector, event) in registrations {
            let address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let token = backend.addListener(
                objectID: systemObject,
                address: address,
                queue: queue,
                handler: { [weak self] in
                    self?.emit(event)
                }
            ) {
                tokens.append(token)
            }
        }

        lock.lock()
        guard isObserving else {
            lock.unlock()
            for token in tokens {
                backend.removeListener(token)
            }
            return
        }
        registeredTokens = tokens
        lock.unlock()
    }

    package func stop() {
        lock.lock()
        guard isObserving else {
            lock.unlock()
            return
        }
        isObserving = false
        let tokens = registeredTokens
        registeredTokens.removeAll()
        lock.unlock()

        for token in tokens {
            backend.removeListener(token)
        }
    }

    private func emit(_ event: AudioInputDeviceChangeEvent) {
        lock.lock()
        let active = isObserving
        lock.unlock()
        guard active else {
            return
        }
        onEvent(event)
    }
}
