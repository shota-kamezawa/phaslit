import CoreAudio
import Darwin
import Foundation
import PhaslitCoreAudioHAL

/// Application-level metadata for a running process supplied by the host environment (e.g. AppKit).
package struct RunningApplicationMetadata: Sendable, Equatable {
    package let bundleID: String?
    package let localizedName: String?
    package let isRegularApp: Bool

    package init(
        bundleID: String?,
        localizedName: String?,
        isRegularApp: Bool
    ) {
        self.bundleID = bundleID
        self.localizedName = localizedName
        self.isRegularApp = isRegularApp
    }
}

/// Resolves host-environment application metadata for a process identifier.
package protocol RunningApplicationMetadataProviding: Sendable {
    func metadata(for pid: pid_t) -> RunningApplicationMetadata?
}

/// Default metadata provider that supplies no UI/application metadata.
package struct NoOpRunningApplicationMetadataProvider: RunningApplicationMetadataProviding {
    package init() {}

    package func metadata(for pid: pid_t) -> RunningApplicationMetadata? {
        nil
    }
}

/// Raw metadata gathered for a Core Audio process before filtering and sorting.
package struct RawAudioProcessDescriptor: Sendable, Equatable {
    package let objectID: AudioObjectID
    package let pid: pid_t
    package let bundleID: String?
    package let localizedAppName: String?
    package let processName: String?
    package let isRegularApp: Bool
    package let isRunning: Bool
    package let isRunningOutput: Bool

    package init(
        objectID: AudioObjectID,
        pid: pid_t,
        bundleID: String?,
        localizedAppName: String?,
        processName: String?,
        isRegularApp: Bool,
        isRunning: Bool,
        isRunningOutput: Bool
    ) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.localizedAppName = localizedAppName
        self.processName = processName
        self.isRegularApp = isRegularApp
        self.isRunning = isRunning
        self.isRunningOutput = isRunningOutput
    }
}

/// Discovers and observes Core Audio processes that can be tapped.
package enum AudioProcessCatalog {
    /// Fetches the current list of eligible audio processes from Core Audio HAL,
    /// excluding the current process to prevent self-tapping feedback loops.
    package static func fetchProcesses(
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        metadataProvider: any RunningApplicationMetadataProviding = NoOpRunningApplicationMetadataProvider()
    ) throws -> [AudioProcess] {
        try fetchProcesses(
            excludingPID: excludingPID,
            metadataProvider: metadataProvider,
            objectListProvider: { try CoreAudioHAL.processObjectList() },
            pidProvider: { CoreAudioHAL.processPID(for: $0) },
            bundleIDProvider: { CoreAudioHAL.processBundleID(for: $0) },
            processNameProvider: { readProcessName(for: $0) },
            isRunningProvider: { CoreAudioHAL.processIsRunning(for: $0) },
            isRunningOutputProvider: { CoreAudioHAL.processIsRunningOutput(for: $0) }
        )
    }

    static func fetchProcesses(
        excludingPID: pid_t,
        metadataProvider: any RunningApplicationMetadataProviding,
        objectListProvider: () throws -> [AudioObjectID],
        pidProvider: (AudioObjectID) -> pid_t?,
        bundleIDProvider: (AudioObjectID) -> String?,
        processNameProvider: (pid_t) -> String?,
        isRunningProvider: (AudioObjectID) -> Bool,
        isRunningOutputProvider: (AudioObjectID) -> Bool
    ) throws -> [AudioProcess] {
        let objectIDs = try objectListProvider()
        var descriptors: [RawAudioProcessDescriptor] = []
        descriptors.reserveCapacity(objectIDs.count)

        for objectID in objectIDs {
            guard let pid = pidProvider(objectID) else {
                continue
            }
            let appMetadata = metadataProvider.metadata(for: pid)
            let bundleID = bundleIDProvider(objectID) ?? appMetadata?.bundleID
            let localizedAppName = appMetadata?.localizedName
            let processName = processNameProvider(pid)
            let isRegularApp = appMetadata?.isRegularApp ?? false
            let isRunning = isRunningProvider(objectID)
            let isRunningOutput = isRunningOutputProvider(objectID)

            descriptors.append(
                RawAudioProcessDescriptor(
                    objectID: objectID,
                    pid: pid,
                    bundleID: bundleID,
                    localizedAppName: localizedAppName,
                    processName: processName,
                    isRegularApp: isRegularApp,
                    isRunning: isRunning,
                    isRunningOutput: isRunningOutput
                )
            )
        }

        return buildProcessList(from: descriptors, excludingPID: excludingPID)
    }

    /// Filters, resolves display names, and sorts raw process descriptors into user-facing processes.
    ///
    /// Processes actively outputting audio are always included (even helper processes without a regular UI)
    /// and sorted ahead of idle regular applications.
    package static func buildProcessList(
        from descriptors: [RawAudioProcessDescriptor],
        excludingPID: pid_t
    ) -> [AudioProcess] {
        let filtered = descriptors.compactMap { descriptor -> AudioProcess? in
            guard descriptor.pid != excludingPID else {
                return nil
            }
            guard descriptor.isRunningOutput || descriptor.isRegularApp else {
                return nil
            }
            let name = resolveDisplayName(for: descriptor)
            return AudioProcess(
                id: descriptor.objectID,
                pid: descriptor.pid,
                bundleID: descriptor.bundleID,
                name: name,
                isRunning: descriptor.isRunning,
                isRunningOutput: descriptor.isRunningOutput
            )
        }

        return filtered.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput {
                return lhs.isRunningOutput && !rhs.isRunningOutput
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.pid < rhs.pid
        }
    }

    private static func resolveDisplayName(for descriptor: RawAudioProcessDescriptor) -> String {
        if let appName = descriptor.localizedAppName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !appName.isEmpty
        {
            return appName
        }
        if let procName = descriptor.processName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !procName.isEmpty
        {
            return procName
        }
        if let bundleID = descriptor.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !bundleID.isEmpty
        {
            return bundleID
        }
        return "Process \(descriptor.pid)"
    }

    internal static func readProcessName(for pid: pid_t) -> String? {
        guard pid > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else {
            return nil
        }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Observes Core Audio HAL process list changes and invokes a callback when processes appear or disappear.
package final class AudioProcessListObserver: @unchecked Sendable {
    private let queue: DispatchQueue
    private let listenerBackend: any HALPropertyListenerBackend
    private let onChange: @Sendable () -> Void
    private var listenerToken: HALPropertyListenerToken?
    private let lock = NSLock()
    private var isStarting = false
    private var isObserving = false

    package convenience init(
        queue: DispatchQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.process-list-observer"),
        onChange: @escaping @Sendable () -> Void
    ) {
        self.init(
            queue: queue,
            listenerBackend: LiveHALPropertyListenerBackend(),
            onChange: onChange
        )
    }

    internal init(
        queue: DispatchQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.process-list-observer"),
        listenerBackend: any HALPropertyListenerBackend,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.queue = queue
        self.listenerBackend = listenerBackend
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Starts observing HAL process object list notifications.
    package func start() {
        lock.lock()
        guard !isObserving, !isStarting else {
            lock.unlock()
            return
        }
        isStarting = true
        lock.unlock()

        let address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let token = listenerBackend.addListener(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            address: address,
            queue: queue
        ) { [weak self] in
            self?.handleChange()
        }

        lock.lock()
        guard isStarting else {
            lock.unlock()
            if let token {
                listenerBackend.removeListener(token)
            }
            return
        }
        isStarting = false
        if let token {
            listenerToken = token
            isObserving = true
        }
        lock.unlock()
    }

    /// Stops observing HAL process object list notifications.
    package func stop() {
        lock.lock()
        isStarting = false
        guard isObserving, let token = listenerToken else {
            lock.unlock()
            return
        }
        listenerToken = nil
        isObserving = false
        lock.unlock()

        listenerBackend.removeListener(token)
    }

    private func handleChange() {
        lock.lock()
        let observing = isObserving
        lock.unlock()
        guard observing else {
            return
        }
        onChange()
    }
}
