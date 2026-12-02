import AppKit
import CoreAudio
import Darwin
import Foundation

/// Raw metadata gathered for a Core Audio process before filtering and sorting.
public struct RawAudioProcessDescriptor: Sendable, Equatable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let localizedAppName: String?
    public let processName: String?
    public let isRegularApp: Bool
    public let isRunning: Bool
    public let isRunningOutput: Bool

    public init(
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
public enum AudioProcessCatalog {
    /// Fetches the current list of eligible audio processes from Core Audio HAL,
    /// excluding the current process to prevent self-tapping feedback loops.
    public static func fetchProcesses(
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) throws -> [AudioProcess] {
        let objectIDs = try CoreAudioHAL.processObjectList()
        var descriptors: [RawAudioProcessDescriptor] = []
        descriptors.reserveCapacity(objectIDs.count)

        for objectID in objectIDs {
            guard let pid = CoreAudioHAL.processPID(for: objectID) else {
                continue
            }
            let runningApp = NSRunningApplication(processIdentifier: pid)
            let bundleID = CoreAudioHAL.processBundleID(for: objectID) ?? runningApp?.bundleIdentifier
            let localizedAppName = runningApp?.localizedName
            let processName = readProcessName(for: pid)
            let isRegularApp = runningApp?.activationPolicy == .regular
            let isRunning = CoreAudioHAL.processIsRunning(for: objectID)
            let isRunningOutput = CoreAudioHAL.processIsRunningOutput(for: objectID)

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
    public static func buildProcessList(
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

    private static func readProcessName(for pid: pid_t) -> String? {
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
public final class AudioProcessListObserver: @unchecked Sendable {
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private let lock = NSLock()
    private var isObserving = false

    public init(
        queue: DispatchQueue = DispatchQueue(label: "io.github.shota-kamezawa.phaslit.process-list-observer"),
        onChange: @escaping @Sendable () -> Void
    ) {
        self.queue = queue
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Starts observing HAL process object list notifications.
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !isObserving else {
            return
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let callback = onChange
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            callback()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        if status == noErr {
            listenerBlock = block
            isObserving = true
        }
    }

    /// Stops observing HAL process object list notifications.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard isObserving, let block = listenerBlock else {
            return
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        listenerBlock = nil
        isObserving = false
    }
}
