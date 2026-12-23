import CoreAudio
import Foundation

/// Metadata describing an audio output device.
package struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    package let id: AudioDeviceID
    package let uid: String
    package let name: String
    package let outputChannelCount: Int
    package let sampleRate: Double
    package let transportType: AudioDeviceTransportType
    package let isDefault: Bool

    package init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        outputChannelCount: Int = 0,
        sampleRate: Double = 0,
        transportType: AudioDeviceTransportType = .other,
        isDefault: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.outputChannelCount = outputChannelCount
        self.sampleRate = sampleRate
        self.transportType = transportType
        self.isDefault = isDefault
    }
}

/// Raw metadata gathered for a Core Audio device before filtering and sorting into `AudioOutputDevice`s.
package struct RawAudioOutputDeviceDescriptor: Equatable, Sendable {
    package let id: AudioDeviceID
    package let uid: String?
    package let name: String?
    package let outputChannelCount: Int
    package let sampleRate: Double
    package let transportType: AudioDeviceTransportType
    package let isAlive: Bool
    package let isHidden: Bool

    package init(
        id: AudioDeviceID,
        uid: String?,
        name: String?,
        outputChannelCount: Int,
        sampleRate: Double,
        transportType: AudioDeviceTransportType = .other,
        isAlive: Bool = true,
        isHidden: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.outputChannelCount = outputChannelCount
        self.sampleRate = sampleRate
        self.transportType = transportType
        self.isAlive = isAlive
        self.isHidden = isHidden
    }
}

/// Shared output target selection used across all Phaslit audio engines.
package enum AudioOutputDeviceSelection: Equatable, Hashable, Sendable {
    /// Follow the current macOS system default output device.
    case systemDefault
    /// Pin output to a specific Core Audio device identified by its persistent UID.
    case device(uid: String)

    /// Normalizes a raw optional UID (e.g. from persisted settings) into a valid selection.
    /// `nil` or whitespace-only UIDs resolve to `.systemDefault`.
    package init(deviceUID: String?) {
        let trimmed = deviceUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            self = .device(uid: trimmed)
        } else {
            self = .systemDefault
        }
    }

    /// Returns the explicit device UID when pinned, or `nil` when following `.systemDefault`.
    package var deviceUID: String? {
        switch self {
        case .systemDefault:
            return nil
        case .device(let uid):
            return uid
        }
    }

    /// Returns `true` when following the macOS system default output device.
    package var isSystemDefault: Bool {
        if case .systemDefault = self {
            return true
        }
        return false
    }
}

/// Result of resolving an `AudioOutputDeviceSelection` against available Core Audio output devices.
package struct AudioOutputDeviceResolution: Equatable, Sendable {
    /// The active output device that engines should target.
    package let device: AudioOutputDevice
    /// `true` when an explicitly requested UID was missing or not alive and resolution fell back to system default.
    package let didFallbackToSystemDefault: Bool
    /// The requested UID that could not be resolved when `didFallbackToSystemDefault` is `true`, otherwise `nil`.
    package let unavailableDeviceUID: String?

    package init(
        device: AudioOutputDevice,
        didFallbackToSystemDefault: Bool = false,
        unavailableDeviceUID: String? = nil
    ) {
        self.device = device
        self.didFallbackToSystemDefault = didFallbackToSystemDefault
        self.unavailableDeviceUID = unavailableDeviceUID
    }
}

/// Abstraction for querying available audio output devices (injectable for testing and audio engines).
package protocol AudioOutputDeviceCataloging: Sendable {
    func fetchOutputDevices() throws -> [AudioOutputDevice]
    func fetchDefaultOutputDevice() throws -> AudioOutputDevice?
}

/// Discovers, filters, and resolves Core Audio output devices.
package enum AudioOutputDeviceCatalog {
    /// UID prefixes reserved for Phaslit-managed temporary private aggregate devices, excluded from user lists.
    package static let defaultExcludedUIDPrefixes: [String] =
        AudioInputDeviceCatalog.defaultExcludedUIDPrefixes

    /// Fetches all active Core Audio devices that provide at least one output channel.
    package static func fetchOutputDevices(
        excludingUIDPrefixes: [String] = defaultExcludedUIDPrefixes
    ) throws -> [AudioOutputDevice] {
        let deviceIDs = try CoreAudioHAL.allDeviceIDs()
        let defaultID = try? CoreAudioHAL.defaultOutputDeviceID()
        var descriptors: [RawAudioOutputDeviceDescriptor] = []
        descriptors.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            let outputChannels = CoreAudioHAL.outputChannelCount(for: deviceID)
            guard outputChannels > 0 else {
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
                RawAudioOutputDeviceDescriptor(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    outputChannelCount: outputChannels,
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

    /// Fetches the current default audio output device, returning `nil` if no default output device is configured.
    package static func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
        try fetchDefaultOutputDevice(provider: { try CoreAudioHAL.defaultOutputDevice() })
    }

    internal static func fetchDefaultOutputDevice(
        provider: () throws -> AudioOutputDevice
    ) throws -> AudioOutputDevice? {
        do {
            return try provider()
        } catch AudioCaptureError.noDefaultOutputDevice {
            return nil
        }
    }

    /// Filters, normalizes, and deterministically sorts raw output device descriptors.
    ///
    /// - Excludes dead devices, devices with `outputChannelCount <= 0`, missing/empty UIDs, and
    ///   internal devices matching `excludingUIDPrefixes`.
    /// - Places the system default output device first, followed by remaining devices sorted
    ///   case-insensitively by name, then by UID and device ID.
    package static func buildDeviceList(
        from descriptors: [RawAudioOutputDeviceDescriptor],
        defaultDeviceID: AudioDeviceID?,
        excludingUIDPrefixes: [String] = defaultExcludedUIDPrefixes
    ) -> [AudioOutputDevice] {
        let filtered = descriptors.compactMap { descriptor -> AudioOutputDevice? in
            guard descriptor.isAlive, !descriptor.isHidden, descriptor.outputChannelCount > 0 else {
                return nil
            }
            guard let rawUID = descriptor.uid?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawUID.isEmpty
            else {
                return nil
            }
            if excludingUIDPrefixes.contains(where: { !$0.isEmpty && rawUID.hasPrefix($0) }) {
                return nil
            }
            let resolvedName = resolveDisplayName(for: descriptor)
            if AudioInputDeviceCatalog.defaultExcludedNamePrefixes.contains(where: { resolvedName.hasPrefix($0) }) {
                return nil
            }
            return AudioOutputDevice(
                id: descriptor.id,
                uid: rawUID,
                name: resolvedName,
                outputChannelCount: descriptor.outputChannelCount,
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

    /// Resolves `selection` against an in-memory device list, falling back to the system default when an
    /// explicitly requested UID is missing or not alive.
    package static func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection,
        in availableDevices: [AudioOutputDevice],
        defaultDevice: AudioOutputDevice? = nil,
        isAlive: (AudioDeviceID) -> Bool = { _ in true }
    ) throws -> AudioOutputDeviceResolution {
        try resolveOutputDevice(
            for: selection,
            in: availableDevices,
            defaultDeviceProvider: { defaultDevice ?? availableDevices.first(where: \.isDefault) },
            isAlive: isAlive
        )
    }

    /// Resolves `selection` using an injected `AudioOutputDeviceCataloging` implementation.
    package static func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection,
        using catalog: any AudioOutputDeviceCataloging,
        isAlive: (AudioDeviceID) -> Bool = { _ in true }
    ) throws -> AudioOutputDeviceResolution {
        switch selection {
        case .systemDefault:
            return try resolveOutputDevice(
                for: selection,
                in: [],
                defaultDeviceProvider: { try catalog.fetchDefaultOutputDevice() },
                isAlive: isAlive
            )

        case .device:
            let availableDevices = try catalog.fetchOutputDevices()
            return try resolveOutputDevice(
                for: selection,
                in: availableDevices,
                defaultDeviceProvider: {
                    if let listedDefault = availableDevices.first(where: \.isDefault),
                        isAlive(listedDefault.id)
                    {
                        return listedDefault
                    }
                    return try catalog.fetchDefaultOutputDevice()
                },
                isAlive: isAlive
            )
        }
    }

    private static func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection,
        in availableDevices: [AudioOutputDevice],
        defaultDeviceProvider: () throws -> AudioOutputDevice?,
        isAlive: (AudioDeviceID) -> Bool
    ) throws -> AudioOutputDeviceResolution {
        switch selection {
        case .systemDefault:
            guard let resolvedDefault = try defaultDeviceProvider(), isAlive(resolvedDefault.id) else {
                throw AudioCaptureError.noDefaultOutputDevice
            }
            return AudioOutputDeviceResolution(
                device: resolvedDefault,
                didFallbackToSystemDefault: false,
                unavailableDeviceUID: nil
            )

        case .device(let rawUID):
            let trimmedUID = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUID.isEmpty,
                let matched = availableDevices.first(where: { $0.uid == trimmedUID }),
                isAlive(matched.id)
            {
                return AudioOutputDeviceResolution(
                    device: matched,
                    didFallbackToSystemDefault: false,
                    unavailableDeviceUID: nil
                )
            }

            guard let resolvedDefault = try defaultDeviceProvider(), isAlive(resolvedDefault.id) else {
                throw AudioCaptureError.noDefaultOutputDevice
            }
            return AudioOutputDeviceResolution(
                device: resolvedDefault,
                didFallbackToSystemDefault: true,
                unavailableDeviceUID: trimmedUID.isEmpty ? nil : trimmedUID
            )
        }
    }

    /// Resolves `selection` against the live Core Audio HAL.
    package static func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection
    ) throws -> AudioOutputDeviceResolution {
        try resolveOutputDevice(
            for: selection,
            using: CoreAudioOutputDeviceCatalog(),
            isAlive: CoreAudioHAL.isDeviceAlive
        )
    }

    private static func resolveDisplayName(for descriptor: RawAudioOutputDeviceDescriptor) -> String {
        if let name = descriptor.name?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty
        {
            return name
        }
        return "Unknown Output Device"
    }
}

/// Live Core Audio HAL catalog implementation for production use.
package struct CoreAudioOutputDeviceCatalog: AudioOutputDeviceCataloging {
    package init() {}

    package func fetchOutputDevices() throws -> [AudioOutputDevice] {
        try AudioOutputDeviceCatalog.fetchOutputDevices()
    }

    package func fetchDefaultOutputDevice() throws -> AudioOutputDevice? {
        try AudioOutputDeviceCatalog.fetchDefaultOutputDevice()
    }
}

/// Notifications emitted when Core Audio output devices are plugged, unplugged, or re-selected as default.
package enum AudioOutputDeviceChangeEvent: Equatable, Sendable {
    /// The HAL device list changed (`kAudioHardwarePropertyDevices`).
    case deviceListChanged
    /// The system default output device changed (`kAudioHardwarePropertyDefaultOutputDevice`).
    case defaultOutputDeviceChanged
}

/// Active handle that observes Core Audio output device list and default output device changes.
package protocol AudioOutputDeviceObserving: AnyObject, Sendable {
    /// Starts observing HAL notifications. Must be idempotent.
    func start()
    /// Stops observing and releases all HAL property listeners. Must be idempotent.
    func stop()
}

/// Factory that creates an `AudioOutputDeviceObserving` instance for a callback handler.
package protocol AudioOutputDeviceObserverFactory: Sendable {
    func makeObserver(
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
    ) -> any AudioOutputDeviceObserving
}

/// No-op observer factory for tests that do not attach to live Core Audio HAL.
package final class NoOpAudioOutputDeviceObserverFactory: AudioOutputDeviceObserverFactory {
    package init() {}

    package func makeObserver(
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
    ) -> any AudioOutputDeviceObserving {
        NoOpAudioOutputDeviceObserver()
    }
}

private final class NoOpAudioOutputDeviceObserver: AudioOutputDeviceObserving {
    func start() {}
    func stop() {}
}

/// Production factory creating live Core Audio HAL output device observers.
package final class CoreAudioOutputDeviceObserverFactory: AudioOutputDeviceObserverFactory {
    package init() {}

    package func makeObserver(
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
    ) -> any AudioOutputDeviceObserving {
        CoreAudioOutputDeviceObserver(onEvent: onEvent)
    }
}

/// Observes Core Audio HAL device list changes (`kAudioHardwarePropertyDevices`) and
/// default output device changes (`kAudioHardwarePropertyDefaultOutputDevice`).
package final class CoreAudioOutputDeviceObserver: AudioOutputDeviceObserving, @unchecked Sendable {
    private let queue: DispatchQueue
    private let onEvent: @Sendable (AudioOutputDeviceChangeEvent) -> Void
    private let backend: any HALPropertyListenerBackend
    private let lock = NSLock()

    private var registeredTokens: [HALPropertyListenerToken] = []
    private var isObserving = false

    package init(
        queue: DispatchQueue = DispatchQueue(
            label: "io.github.shota-kamezawa.phaslit.output-device-observer"
        ),
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
    ) {
        self.queue = queue
        self.onEvent = onEvent
        self.backend = LiveHALPropertyListenerBackend()
    }

    internal init(
        queue: DispatchQueue = DispatchQueue(
            label: "io.github.shota-kamezawa.phaslit.output-device-observer"
        ),
        backend: any HALPropertyListenerBackend,
        onEvent: @escaping @Sendable (AudioOutputDeviceChangeEvent) -> Void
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
        let registrations: [(AudioObjectPropertySelector, AudioOutputDeviceChangeEvent)] = [
            (kAudioHardwarePropertyDevices, .deviceListChanged),
            (kAudioHardwarePropertyDefaultOutputDevice, .defaultOutputDeviceChanged),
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

    private func emit(_ event: AudioOutputDeviceChangeEvent) {
        lock.lock()
        let active = isObserving
        lock.unlock()
        guard active else {
            return
        }
        onEvent(event)
    }
}
