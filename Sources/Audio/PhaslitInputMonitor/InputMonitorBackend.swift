import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitLocalization

/// Errors that can occur during low-latency hardware input monitoring.
package enum InputMonitorError: Error, LocalizedError, Sendable, Equatable {
    case microphonePermissionDenied(status: MicrophonePermissionStatus)
    case noDefaultInputDevice
    case noDefaultOutputDevice
    case inputDeviceUnavailable(name: String)
    case outputDeviceUnavailable(name: String)
    case devicePropertyUnavailable(property: String, status: OSStatus)
    case aggregateDeviceCreationFailed(status: OSStatus)
    case unsupportedAudioFormat(description: String)
    case ioProcCreationFailed(status: OSStatus)
    case ioStartFailed(status: OSStatus)
    case unexpected(description: String)

    /// Indicates whether this error is caused by missing microphone / audio input authorization.
    package var isPermissionError: Bool {
        if case .microphonePermissionDenied = self {
            return true
        }
        return false
    }

    /// Indicates whether retrying session setup after a short delay may recover from a transient
    /// Core Audio hardware transition (such as default output switching or sample-rate changes).
    package var isRetryableOnReconfiguration: Bool {
        switch self {
        case .microphonePermissionDenied, .noDefaultInputDevice, .inputDeviceUnavailable:
            return false
        case .noDefaultOutputDevice,
            .outputDeviceUnavailable,
            .devicePropertyUnavailable,
            .aggregateDeviceCreationFailed,
            .unsupportedAudioFormat,
            .ioProcCreationFailed,
            .ioStartFailed,
            .unexpected:
            return true
        }
    }

    /// Wraps any thrown `Error` into an `InputMonitorError`, preserving existing `InputMonitorError`
    /// values and translating `AudioCaptureError` cases cleanly.
    package static func wrap(_ error: any Error) -> InputMonitorError {
        if let monitorError = error as? InputMonitorError {
            return monitorError
        }
        if let captureError = error as? AudioCaptureError {
            switch captureError {
            case .permissionDenied:
                return .microphonePermissionDenied(status: .denied)
            case .noDefaultInputDevice:
                return .noDefaultInputDevice
            case .noDefaultOutputDevice:
                return .noDefaultOutputDevice
            case .outputDeviceUnavailable(let name):
                return .outputDeviceUnavailable(name: name)
            case .devicePropertyUnavailable(let property, let status):
                return .devicePropertyUnavailable(property: property, status: status)
            case .aggregateDeviceCreationFailed(let status):
                return .aggregateDeviceCreationFailed(status: status)
            case .unsupportedAudioFormat(let description):
                return .unsupportedAudioFormat(description: description)
            case .ioProcCreationFailed(let status):
                return .ioProcCreationFailed(status: status)
            case .ioStartFailed(let status):
                return .ioStartFailed(status: status)
            case .selfProcessNotFound, .processNotFound, .tapCreationFailed, .unexpected:
                return .unexpected(description: captureError.localizedDescription)
            }
        }
        return .unexpected(description: error.localizedDescription)
    }

    package var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied(let status):
            switch status {
            case .notDetermined:
                return PhaslitL10n.string("error.inputMonitor.micPermissionNotDetermined")
            case .restricted:
                return PhaslitL10n.string("error.inputMonitor.micPermissionRestricted")
            case .denied, .authorized:
                return PhaslitL10n.string("error.inputMonitor.micPermissionDenied")
            }
        case .noDefaultInputDevice:
            return PhaslitL10n.string("error.inputMonitor.noDefaultInputDevice")
        case .noDefaultOutputDevice:
            return PhaslitL10n.string("error.inputMonitor.noDefaultOutputDevice")
        case .inputDeviceUnavailable(let name):
            return PhaslitL10n.format("error.inputMonitor.inputDeviceUnavailable", name)
        case .outputDeviceUnavailable(let name):
            return PhaslitL10n.format("error.inputMonitor.outputDeviceUnavailable", name)
        case .devicePropertyUnavailable(let property, let status):
            return PhaslitL10n.format(
                "error.inputMonitor.devicePropertyUnavailable",
                property,
                AudioCaptureError.formatStatus(status)
            )
        case .aggregateDeviceCreationFailed(let status):
            return PhaslitL10n.format(
                "error.inputMonitor.aggregateDeviceCreationFailed",
                AudioCaptureError.formatStatus(status)
            )
        case .unsupportedAudioFormat(let description):
            return PhaslitL10n.format("error.inputMonitor.unsupportedAudioFormat", description)
        case .ioProcCreationFailed(let status):
            return PhaslitL10n.format(
                "error.inputMonitor.ioProcCreationFailed",
                AudioCaptureError.formatStatus(status)
            )
        case .ioStartFailed(let status):
            return PhaslitL10n.format(
                "error.inputMonitor.ioStartFailed",
                AudioCaptureError.formatStatus(status)
            )
        case .unexpected(let description):
            return PhaslitL10n.format("error.inputMonitor.unexpected", description)
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .microphonePermissionDenied(let status):
            switch status {
            case .notDetermined:
                return PhaslitL10n.string("error.inputMonitor.recovery.micNotDetermined")
            case .restricted:
                return PhaslitL10n.string("error.inputMonitor.recovery.micRestricted")
            case .denied, .authorized:
                return PhaslitL10n.string("error.inputMonitor.recovery.micDenied")
            }
        case .noDefaultInputDevice, .inputDeviceUnavailable:
            return PhaslitL10n.string("error.inputMonitor.recovery.inputDevice")
        case .noDefaultOutputDevice, .outputDeviceUnavailable:
            return PhaslitL10n.string("error.inputMonitor.recovery.outputDevice")
        case .devicePropertyUnavailable, .aggregateDeviceCreationFailed, .ioProcCreationFailed, .ioStartFailed:
            return PhaslitL10n.string("error.inputMonitor.recovery.deviceOperation")
        case .unsupportedAudioFormat:
            return PhaslitL10n.string("error.inputMonitor.recovery.unsupportedFormat")
        case .unexpected:
            return PhaslitL10n.string("error.inputMonitor.recovery.unexpected")
        }
    }
}

/// Active low-latency hardware input monitoring session handle owned by `InputMonitorAudioEngine`.
package protocol InputMonitorSession: AnyObject, Sendable {
    /// Hardware input device currently being monitored.
    var inputDevice: AudioInputDevice { get }
    /// Hardware output device currently receiving the monitored audio.
    var outputDevice: AudioOutputDevice { get }
    /// Resolution details describing the active output device and whether startup fell back
    /// from an unavailable explicit UID to the system default device.
    var outputDeviceResolution: AudioOutputDeviceResolution { get }
    /// Requested I/O buffer size preset for this session.
    var requestedBufferSize: InputMonitorBufferSize { get }
    /// Actual Core Audio I/O buffer size in frames applied to the device (after range clamping).
    var actualBufferFrameSize: UInt32 { get }
    /// `true` when monitoring spans distinct input/output devices via a Private Aggregate Device.
    var isAggregateDevice: Bool { get }
    /// Latest pre-gain input level measurement published from the real-time audio thread.
    var levelSnapshot: InputMonitorLevelSnapshot { get }
    /// Latest input-to-output round-trip latency metrics, or `nil` when torn down or unavailable.
    var latencyMetrics: InputMonitorLatencyMetrics? { get }
    /// Stops audio I/O and releases all underlying Core Audio resources. Must be idempotent.
    func teardown()
}

extension InputMonitorSession {
    package var outputDeviceResolution: AudioOutputDeviceResolution {
        AudioOutputDeviceResolution(device: outputDevice)
    }

    package var levelSnapshot: InputMonitorLevelSnapshot {
        .silent
    }

    package var latencyMetrics: InputMonitorLatencyMetrics? {
        nil
    }
}

/// Backend responsible for creating Core Audio low-latency input monitoring sessions.
package protocol InputMonitorBackend: Sendable {
    /// Starts a live hardware input monitoring session routing `inputDevice` to the system default
    /// output device with `bufferSize` and lock-free parameter updates from `controlStore`.
    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession

    /// Starts a live hardware input monitoring session routing `inputDevice` to the output device
    /// resolved from `outputDeviceSelection` with `bufferSize` and lock-free parameter updates.
    func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any InputMonitorSession
}

extension InputMonitorBackend {
    package func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any InputMonitorSession {
        try startSession(
            inputDevice: inputDevice,
            bufferSize: bufferSize,
            controlStore: controlStore
        )
    }
}

/// Real-time render context passed as `inClientData` to `inputMonitorIOProc`.
///
/// Holds exclusively POD value types and raw C atomic pointers so the real-time Core Audio IOProc
/// performs zero heap allocations, zero locks, and zero Swift ARC traffic. Owning boxes
/// (`controlStore`, `levelBox`, `latencySnapshotBox`) are retained by `CoreAudioInputMonitorSession`
/// until strictly after `AudioDeviceStop` completes.
internal struct InputMonitorRenderContext {
    let layout: InputMonitorLayout
    let sampleRate: Double
    let controlPointer: UnsafePointer<PhaslitAtomicInputMonitorControl>
    let levelPointer: UnsafeMutablePointer<PhaslitAtomicInputMonitorLevel>
    let latencyPointer: UnsafeMutablePointer<PhaslitAtomicLatencySnapshot>
    var cachedParameters: InputMonitorParameters
    var gainSmoother: InputMonitorGainSmoother
}

/// C-compatible Core Audio IOProc executing on the real-time audio thread.
///
/// Performs zero-STFT direct passthrough routing with lock-free control updates, per-sample 1-pole
/// gain smoothing, pre-gain peak/RMS/clipping level publication, and `inOutputTime - inInputTime`
/// latency measurement publication.
internal let inputMonitorIOProc: AudioDeviceIOProc = {
    _, _, inInputData, inInputTime, outOutputData, inOutputTime, inClientData in
    guard let inClientData else {
        return noErr
    }
    let context = inClientData.assumingMemoryBound(to: InputMonitorRenderContext.self)

    if let latestParameters = InputMonitorControlStore.tryLoadRealtime(
        from: context.pointee.controlPointer
    ) {
        context.pointee.cachedParameters = latestParameters
    }

    let routingResult = InputMonitorBufferRouter.route(
        input: inInputData,
        output: outOutputData,
        layout: context.pointee.layout,
        parameters: context.pointee.cachedParameters,
        gainSmoother: &context.pointee.gainSmoother
    )

    InputMonitorLevelBox.storeRealtime(
        routingResult.levelSnapshot,
        into: context.pointee.levelPointer
    )

    let inFlags = inInputTime.pointee.mFlags
    let outFlags = inOutputTime.pointee.mFlags
    if inFlags.contains(.sampleTimeValid) && outFlags.contains(.sampleTimeValid) {
        let deltaFrames = inOutputTime.pointee.mSampleTime - inInputTime.pointee.mSampleTime
        if deltaFrames.isFinite && deltaFrames >= 0 {
            phaslit_atomic_latency_store(
                context.pointee.latencyPointer,
                deltaFrames,
                context.pointee.sampleRate,
                UInt32(max(0, routingResult.routedFrames)),
                true
            )
        }
    }

    return noErr
}

/// Captured HAL latency topology for an active `CoreAudioInputMonitorSession`.
internal enum InputMonitorHALLatencyTopology: Equatable, Sendable {
    case singleDevice(CoreAudioDeviceLatencyInfo)
    case aggregateDevice(
        aggregate: CoreAudioDeviceLatencyInfo,
        inputDevice: CoreAudioDeviceLatencyInfo,
        outputDevice: CoreAudioDeviceLatencyInfo
    )

    var isAggregateDevice: Bool {
        if case .aggregateDevice = self {
            return true
        }
        return false
    }

    func computeMetrics(
        sampleRate: Double,
        measuredSnapshot: MeasuredIOLatencySnapshot?
    ) -> InputMonitorLatencyMetrics {
        switch self {
        case .singleDevice(let halInfo):
            return AudioLatencyCalculator.inputMonitorMetrics(
                sampleRate: sampleRate,
                halInfo: halInfo,
                isAggregateDevice: false,
                measuredSnapshot: measuredSnapshot
            )
        case .aggregateDevice(let aggregate, let inputDevice, let outputDevice):
            return AudioLatencyCalculator.inputMonitorMetrics(
                sampleRate: sampleRate,
                aggregateHALInfo: aggregate,
                inputDeviceHALInfo: inputDevice,
                outputDeviceHALInfo: outputDevice,
                measuredSnapshot: measuredSnapshot
            )
        }
    }
}

/// Injectable control-thread Core Audio HAL operations for deterministic unit testing.
///
/// Used exclusively on non-real-time setup and teardown paths; the real-time IOProc
/// (`inputMonitorIOProc`) remains zero-allocation, zero-lock, and zero-ARC.
internal struct CoreAudioInputMonitorHAL: Sendable {
    let outputDevices: @Sendable () throws -> [AudioOutputDevice]
    let isDeviceAlive: @Sendable (AudioDeviceID) -> Bool
    let defaultOutputDevice: @Sendable () throws -> AudioOutputDevice
    let streamConfigurationChannelCounts: @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [Int]
    let streamIDs: @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [AudioStreamID]
    let nominalSampleRate: @Sendable (AudioDeviceID) -> Double?
    let isBufferFrameSizeSettable: @Sendable (AudioDeviceID) -> Bool
    let setBufferFrameSize: @Sendable (InputMonitorBufferSize, AudioDeviceID) throws -> UInt32
    let bufferFrameSize: @Sendable (AudioDeviceID) -> UInt32?
    let streamVirtualFormat: @Sendable (AudioStreamID) throws -> AudioStreamBasicDescription
    let deviceStreamFormat: @Sendable (AudioDeviceID, AudioObjectPropertyScope) throws -> AudioStreamBasicDescription
    let deviceLatencyInfo: @Sendable (AudioDeviceID, Double) -> CoreAudioDeviceLatencyInfo
    let createAggregateDevice: @Sendable (CFDictionary) -> (OSStatus, AudioDeviceID)
    let destroyAggregateDevice: @Sendable (AudioDeviceID) -> OSStatus
    let createIOProcID:
        @Sendable (AudioDeviceID, AudioDeviceIOProc, UnsafeMutableRawPointer?) -> (OSStatus, AudioDeviceIOProcID?)
    let destroyIOProcID: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    let startDevice: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    let stopDevice: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus

    static let live = CoreAudioInputMonitorHAL(
        outputDevices: { try AudioOutputDeviceCatalog.fetchOutputDevices() },
        isDeviceAlive: { CoreAudioHAL.isDeviceAlive($0) },
        defaultOutputDevice: { try CoreAudioHAL.defaultOutputDevice() },
        streamConfigurationChannelCounts: { CoreAudioHAL.streamConfigurationChannelCounts(for: $0, scope: $1) },
        streamIDs: { CoreAudioHAL.streamIDs(for: $0, scope: $1) },
        nominalSampleRate: { CoreAudioHAL.nominalSampleRate(for: $0) },
        isBufferFrameSizeSettable: { CoreAudioHAL.isBufferFrameSizeSettable(for: $0) },
        setBufferFrameSize: { try CoreAudioHAL.setBufferFrameSize($0, for: $1) },
        bufferFrameSize: { CoreAudioHAL.bufferFrameSize(for: $0) },
        streamVirtualFormat: { try CoreAudioHAL.streamVirtualFormat(for: $0) },
        deviceStreamFormat: { try CoreAudioHAL.deviceStreamFormat(for: $0, scope: $1) },
        deviceLatencyInfo: { CoreAudioHAL.deviceLatencyInfo(for: $0, fallbackSampleRate: $1) },
        createAggregateDevice: { description in
            var aggregateID = AudioDeviceID(kAudioObjectUnknown)
            let status = AudioHardwareCreateAggregateDevice(description, &aggregateID)
            return (status, aggregateID)
        },
        destroyAggregateDevice: { AudioHardwareDestroyAggregateDevice($0) },
        createIOProcID: { deviceID, ioProc, clientData in
            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcID(deviceID, ioProc, clientData, &procID)
            return (status, procID)
        },
        destroyIOProcID: { AudioDeviceDestroyIOProcID($0, $1) },
        startDevice: { AudioDeviceStart($0, $1) },
        stopDevice: { AudioDeviceStop($0, $1) }
    )
}

/// Production Core Audio backend for low-latency hardware input monitoring.
///
/// Automatically selects the minimal-latency Core Audio topology:
/// - **Single full-duplex device** (`inputDevice == outputDevice`): registers the IOProc directly
///   on the hardware device without creating an Aggregate Device.
/// - **Distinct input and output devices**: creates a temporary Private Aggregate Device with the
///   output device as clock master and `kAudioSubDeviceDriftCompensationKey: true` on the input
///   sub-device to prevent clock drift.
///
/// Requires `NSMicrophoneUsageDescription` in `Resources/Info.plist`, and
/// `com.apple.security.device.audio-input` when building with Hardened Runtime / Notarization.
package final class CoreAudioInputMonitorBackend: InputMonitorBackend, Sendable {
    private let hal: CoreAudioInputMonitorHAL

    package convenience init() {
        self.init(hal: .live)
    }

    internal init(hal: CoreAudioInputMonitorHAL) {
        self.hal = hal
    }

    package func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore
    ) throws -> any InputMonitorSession {
        try startSession(
            inputDevice: inputDevice,
            bufferSize: bufferSize,
            controlStore: controlStore,
            outputDeviceSelection: .systemDefault
        )
    }

    package func startSession(
        inputDevice: AudioInputDevice,
        bufferSize: InputMonitorBufferSize,
        controlStore: InputMonitorControlStore,
        outputDeviceSelection: AudioOutputDeviceSelection
    ) throws -> any InputMonitorSession {
        guard hal.isDeviceAlive(inputDevice.id) else {
            throw InputMonitorError.inputDeviceUnavailable(name: inputDevice.name)
        }

        let outputResolution: AudioOutputDeviceResolution
        do {
            outputResolution = try resolveOutputDevice(for: outputDeviceSelection)
        } catch {
            throw InputMonitorError.wrap(error)
        }
        let baseOutputDevice = outputResolution.device

        let inputDeviceBufferChannelCounts = hal.streamConfigurationChannelCounts(
            inputDevice.id,
            kAudioDevicePropertyScopeInput
        )
        let inputTotalChannels = inputDeviceBufferChannelCounts.reduce(0, +)
        guard inputTotalChannels > 0 else {
            throw InputMonitorError.inputDeviceUnavailable(name: inputDevice.name)
        }

        let outputDeviceBufferChannelCounts = hal.streamConfigurationChannelCounts(
            baseOutputDevice.id,
            kAudioDevicePropertyScopeOutput
        )
        let outputTotalChannels = outputDeviceBufferChannelCounts.reduce(0, +)
        guard outputTotalChannels > 0 else {
            throw InputMonitorError.outputDeviceUnavailable(name: baseOutputDevice.name)
        }

        let useAggregateDevice =
            AggregateDeviceConfiguration.requiresAggregateDevice(
                inputDeviceUID: inputDevice.uid,
                outputDeviceUID: baseOutputDevice.uid
            ) || inputDevice.id != baseOutputDevice.id

        // Track resources so any setup failure rolls back cleanly in reverse order.
        var aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var ioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var renderContext: UnsafeMutablePointer<InputMonitorRenderContext>?
        var didStartIO = false
        let levelBox = InputMonitorLevelBox()
        let latencySnapshotBox = AtomicLatencySnapshotBox()

        func rollback() {
            if didStartIO, let activeProcID = ioProcID, ioDeviceID != kAudioObjectUnknown {
                _ = hal.stopDevice(ioDeviceID, activeProcID)
            }
            if let activeProcID = ioProcID, ioDeviceID != kAudioObjectUnknown {
                _ = hal.destroyIOProcID(ioDeviceID, activeProcID)
            }
            if aggregateDeviceID != kAudioObjectUnknown {
                _ = hal.destroyAggregateDevice(aggregateDeviceID)
            }
            if let context = renderContext {
                context.deinitialize(count: 1)
                context.deallocate()
            }
        }

        return try withExtendedLifetime((controlStore, levelBox, latencySnapshotBox)) {
            do {
                let leadingInputBufferCount: Int
                let leadingInputStreamCount: Int

                if useAggregateDevice {
                    leadingInputBufferCount =
                        hal.streamConfigurationChannelCounts(
                            baseOutputDevice.id,
                            kAudioDevicePropertyScopeInput
                        ).count
                    leadingInputStreamCount =
                        hal.streamIDs(
                            baseOutputDevice.id,
                            kAudioDevicePropertyScopeInput
                        ).count

                    let aggregateDescription = AggregateDeviceConfiguration.makeInputMonitorDescription(
                        inputDeviceUID: inputDevice.uid,
                        outputDeviceUID: baseOutputDevice.uid
                    )
                    let (aggregateStatus, createdAggregateID) = hal.createAggregateDevice(
                        aggregateDescription as CFDictionary
                    )
                    aggregateDeviceID = createdAggregateID
                    guard aggregateStatus == noErr, aggregateDeviceID != kAudioObjectUnknown else {
                        throw InputMonitorError.aggregateDeviceCreationFailed(status: aggregateStatus)
                    }
                    ioDeviceID = aggregateDeviceID
                } else {
                    leadingInputBufferCount = 0
                    leadingInputStreamCount = 0
                    ioDeviceID = inputDevice.id
                }

                let actualBufferFrameSize = try applyBufferFrameSize(bufferSize, to: ioDeviceID)

                let inputFormat = try resolveInputFormat(
                    ioDeviceID: ioDeviceID,
                    fallbackInputDeviceID: inputDevice.id,
                    leadingInputStreamCount: leadingInputStreamCount
                )
                let outputFormat = try resolveOutputFormat(
                    ioDeviceID: ioDeviceID,
                    fallbackOutputDeviceID: baseOutputDevice.id
                )

                let resolvedSampleRate = Self.resolveSampleRate(
                    outputFormatRate: outputFormat.mSampleRate,
                    inputFormatRate: inputFormat.mSampleRate,
                    deviceNominalRate: hal.nominalSampleRate(ioDeviceID),
                    fallbackOutputRate: baseOutputDevice.sampleRate
                )
                guard resolvedSampleRate > 0 else {
                    throw InputMonitorError.unsupportedAudioFormat(
                        description: "Monitor sample rate is invalid (\(outputFormat.mSampleRate))"
                    )
                }

                let activeInputBufferChannelCounts = hal.streamConfigurationChannelCounts(
                    ioDeviceID,
                    kAudioDevicePropertyScopeInput
                )
                let activeOutputBufferChannelCounts = hal.streamConfigurationChannelCounts(
                    ioDeviceID,
                    kAudioDevicePropertyScopeOutput
                )

                let layout = try InputMonitorLayout.resolve(
                    inputFormat: inputFormat,
                    outputFormat: outputFormat,
                    leadingInputBufferCount: leadingInputBufferCount,
                    inputDeviceBufferChannelCounts: inputDeviceBufferChannelCounts,
                    aggregateInputBufferChannelCounts: activeInputBufferChannelCounts,
                    leadingOutputBufferCount: 0,
                    outputDeviceBufferChannelCounts: outputDeviceBufferChannelCounts,
                    aggregateOutputBufferChannelCounts: activeOutputBufferChannelCounts
                )

                let halTopology: InputMonitorHALLatencyTopology
                if useAggregateDevice {
                    halTopology = .aggregateDevice(
                        aggregate: hal.deviceLatencyInfo(aggregateDeviceID, resolvedSampleRate),
                        inputDevice: hal.deviceLatencyInfo(inputDevice.id, inputDevice.sampleRate),
                        outputDevice: hal.deviceLatencyInfo(baseOutputDevice.id, baseOutputDevice.sampleRate)
                    )
                } else {
                    halTopology = .singleDevice(
                        hal.deviceLatencyInfo(ioDeviceID, resolvedSampleRate)
                    )
                }

                let initialParameters = controlStore.load()
                // Start gain smoother at 0.0 so the initial ~25 ms ramps in click-free.
                let gainSmoother = InputMonitorGainSmoother(
                    initialGain: 0.0,
                    sampleRate: resolvedSampleRate
                )

                let allocatedContext = UnsafeMutablePointer<InputMonitorRenderContext>.allocate(capacity: 1)
                allocatedContext.initialize(
                    to: InputMonitorRenderContext(
                        layout: layout,
                        sampleRate: resolvedSampleRate,
                        controlPointer: UnsafePointer(controlStore.pointer),
                        levelPointer: levelBox.pointer,
                        latencyPointer: latencySnapshotBox.pointer,
                        cachedParameters: initialParameters,
                        gainSmoother: gainSmoother
                    )
                )
                renderContext = allocatedContext

                let (ioProcStatus, createdIOProcID) = hal.createIOProcID(
                    ioDeviceID,
                    inputMonitorIOProc,
                    allocatedContext
                )
                guard ioProcStatus == noErr, let createdIOProcID else {
                    throw InputMonitorError.ioProcCreationFailed(status: ioProcStatus)
                }
                ioProcID = createdIOProcID

                let startStatus = hal.startDevice(ioDeviceID, createdIOProcID)
                guard startStatus == noErr else {
                    throw InputMonitorError.ioStartFailed(status: startStatus)
                }
                didStartIO = true

                let resolvedInputDevice = AudioInputDevice(
                    id: inputDevice.id,
                    uid: inputDevice.uid,
                    name: inputDevice.name,
                    inputChannelCount: inputTotalChannels,
                    sampleRate: hal.nominalSampleRate(inputDevice.id) ?? resolvedSampleRate,
                    transportType: inputDevice.transportType,
                    isDefault: inputDevice.isDefault
                )
                let resolvedOutputDevice = AudioOutputDevice(
                    id: baseOutputDevice.id,
                    uid: baseOutputDevice.uid,
                    name: baseOutputDevice.name,
                    outputChannelCount: baseOutputDevice.outputChannelCount,
                    sampleRate: resolvedSampleRate,
                    transportType: baseOutputDevice.transportType,
                    isDefault: baseOutputDevice.isDefault
                )
                let resolvedOutput = AudioOutputDeviceResolution(
                    device: resolvedOutputDevice,
                    didFallbackToSystemDefault: outputResolution.didFallbackToSystemDefault,
                    unavailableDeviceUID: outputResolution.unavailableDeviceUID
                )

                return CoreAudioInputMonitorSession(
                    inputDevice: resolvedInputDevice,
                    outputDeviceResolution: resolvedOutput,
                    requestedBufferSize: bufferSize,
                    actualBufferFrameSize: actualBufferFrameSize,
                    halTopology: halTopology,
                    controlStore: controlStore,
                    levelBox: levelBox,
                    latencySnapshotBox: latencySnapshotBox,
                    ioDeviceID: ioDeviceID,
                    aggregateDeviceID: aggregateDeviceID,
                    ioProcID: createdIOProcID,
                    renderContext: allocatedContext,
                    hal: hal
                )
            } catch {
                rollback()
                throw InputMonitorError.wrap(error)
            }
        }
    }

    internal func resolveOutputDevice(
        for selection: AudioOutputDeviceSelection
    ) throws -> AudioOutputDeviceResolution {
        switch selection {
        case .systemDefault:
            let defaultDevice = try hal.defaultOutputDevice()
            guard hal.isDeviceAlive(defaultDevice.id) else {
                throw InputMonitorError.outputDeviceUnavailable(name: defaultDevice.name)
            }
            return AudioOutputDeviceResolution(
                device: defaultDevice,
                didFallbackToSystemDefault: false,
                unavailableDeviceUID: nil
            )

        case .device(let rawUID):
            let trimmedUID = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUID.isEmpty {
                let availableDevices = try hal.outputDevices()
                if let matched = availableDevices.first(where: { $0.uid == trimmedUID }),
                    hal.isDeviceAlive(matched.id)
                {
                    return AudioOutputDeviceResolution(
                        device: matched,
                        didFallbackToSystemDefault: false,
                        unavailableDeviceUID: nil
                    )
                }
            }
            let fallbackDefault = try hal.defaultOutputDevice()
            guard hal.isDeviceAlive(fallbackDefault.id) else {
                throw InputMonitorError.outputDeviceUnavailable(name: fallbackDefault.name)
            }
            return AudioOutputDeviceResolution(
                device: fallbackDefault,
                didFallbackToSystemDefault: true,
                unavailableDeviceUID: trimmedUID.isEmpty ? nil : trimmedUID
            )
        }
    }

    // MARK: - Private HAL Helpers

    private func applyBufferFrameSize(
        _ bufferSize: InputMonitorBufferSize,
        to deviceID: AudioDeviceID
    ) throws -> UInt32 {
        if hal.isBufferFrameSizeSettable(deviceID) {
            do {
                return try hal.setBufferFrameSize(bufferSize, deviceID)
            } catch AudioCaptureError.devicePropertyUnavailable(_, let status)
                where status == OSStatus(kAudioHardwareUnsupportedOperationError)
                || status == OSStatus(kAudioHardwareUnknownPropertyError)
            {
                return hal.bufferFrameSize(deviceID) ?? bufferSize.rawValue
            }
        }
        return hal.bufferFrameSize(deviceID) ?? bufferSize.rawValue
    }

    private func resolveInputFormat(
        ioDeviceID: AudioDeviceID,
        fallbackInputDeviceID: AudioDeviceID,
        leadingInputStreamCount: Int
    ) throws -> AudioStreamBasicDescription {
        let streams = hal.streamIDs(
            ioDeviceID,
            kAudioDevicePropertyScopeInput
        )
        if leadingInputStreamCount >= 0,
            leadingInputStreamCount < streams.count,
            let format = try? hal.streamVirtualFormat(streams[leadingInputStreamCount])
        {
            return format
        }
        if let lastStream = streams.last,
            let format = try? hal.streamVirtualFormat(lastStream)
        {
            return format
        }
        if let format = try? hal.deviceStreamFormat(
            ioDeviceID,
            kAudioDevicePropertyScopeInput
        ) {
            return format
        }
        return try hal.deviceStreamFormat(
            fallbackInputDeviceID,
            kAudioDevicePropertyScopeInput
        )
    }

    private func resolveOutputFormat(
        ioDeviceID: AudioDeviceID,
        fallbackOutputDeviceID: AudioDeviceID
    ) throws -> AudioStreamBasicDescription {
        let streams = hal.streamIDs(
            ioDeviceID,
            kAudioDevicePropertyScopeOutput
        )
        if let firstStream = streams.first,
            let format = try? hal.streamVirtualFormat(firstStream)
        {
            return format
        }
        if let format = try? hal.deviceStreamFormat(
            ioDeviceID,
            kAudioDevicePropertyScopeOutput
        ) {
            return format
        }
        return try hal.deviceStreamFormat(
            fallbackOutputDeviceID,
            kAudioDevicePropertyScopeOutput
        )
    }

    internal static func resolveSampleRate(
        outputFormatRate: Double,
        inputFormatRate: Double,
        deviceNominalRate: Double?,
        fallbackOutputRate: Double
    ) -> Double {
        let candidates = [
            outputFormatRate,
            deviceNominalRate ?? 0,
            inputFormatRate,
            fallbackOutputRate,
        ]
        for candidate in candidates where candidate.isFinite && candidate > 0 {
            return candidate
        }
        return 0
    }
}

/// Owns live Core Audio handles for an active input monitoring session and tears them down
/// deterministically (`AudioDeviceStop` -> `AudioDeviceDestroyIOProcID` -> optional Aggregate
/// destruction -> render context deallocation).
package final class CoreAudioInputMonitorSession: InputMonitorSession, @unchecked Sendable {
    package let inputDevice: AudioInputDevice
    package let outputDeviceResolution: AudioOutputDeviceResolution
    package var outputDevice: AudioOutputDevice { outputDeviceResolution.device }
    package let requestedBufferSize: InputMonitorBufferSize
    package let actualBufferFrameSize: UInt32

    private let halTopology: InputMonitorHALLatencyTopology
    private let controlStore: InputMonitorControlStore
    private let levelBox: InputMonitorLevelBox
    private let latencySnapshotBox: AtomicLatencySnapshotBox
    private let hal: CoreAudioInputMonitorHAL

    private let lock = NSLock()
    private var ioDeviceID: AudioDeviceID
    private var aggregateDeviceID: AudioDeviceID
    private var ioProcID: AudioDeviceIOProcID?
    private var renderContext: UnsafeMutablePointer<InputMonitorRenderContext>?
    private var isTornDown = false

    package var isAggregateDevice: Bool {
        halTopology.isAggregateDevice
    }

    internal init(
        inputDevice: AudioInputDevice,
        outputDeviceResolution: AudioOutputDeviceResolution,
        requestedBufferSize: InputMonitorBufferSize,
        actualBufferFrameSize: UInt32,
        halTopology: InputMonitorHALLatencyTopology,
        controlStore: InputMonitorControlStore,
        levelBox: InputMonitorLevelBox,
        latencySnapshotBox: AtomicLatencySnapshotBox,
        ioDeviceID: AudioDeviceID,
        aggregateDeviceID: AudioDeviceID,
        ioProcID: AudioDeviceIOProcID?,
        renderContext: UnsafeMutablePointer<InputMonitorRenderContext>?,
        hal: CoreAudioInputMonitorHAL = .live
    ) {
        self.inputDevice = inputDevice
        self.outputDeviceResolution = outputDeviceResolution
        self.requestedBufferSize = requestedBufferSize
        self.actualBufferFrameSize = actualBufferFrameSize
        self.halTopology = halTopology
        self.controlStore = controlStore
        self.levelBox = levelBox
        self.latencySnapshotBox = latencySnapshotBox
        self.ioDeviceID = ioDeviceID
        self.aggregateDeviceID = aggregateDeviceID
        self.ioProcID = ioProcID
        self.renderContext = renderContext
        self.hal = hal
    }

    deinit {
        teardown()
    }

    package var levelSnapshot: InputMonitorLevelSnapshot {
        lock.lock()
        let active = !isTornDown
        lock.unlock()
        guard active else {
            return .silent
        }
        return levelBox.tryLoad() ?? .silent
    }

    package var latencyMetrics: InputMonitorLatencyMetrics? {
        lock.lock()
        let active = !isTornDown
        lock.unlock()
        guard active else {
            return nil
        }
        let measured = latencySnapshotBox.tryLoad()
        return halTopology.computeMetrics(
            sampleRate: outputDevice.sampleRate,
            measuredSnapshot: measured
        )
    }

    package func teardown() {
        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return
        }
        isTornDown = true

        let activeDeviceID = ioDeviceID
        let activeAggregateID = aggregateDeviceID
        let activeProcID = ioProcID
        let activeContext = renderContext

        ioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        ioProcID = nil
        renderContext = nil
        lock.unlock()

        if let activeProcID, activeDeviceID != kAudioObjectUnknown {
            // AudioDeviceStop blocks until any in-flight IOProc callback completes.
            _ = hal.stopDevice(activeDeviceID, activeProcID)
            _ = hal.destroyIOProcID(activeDeviceID, activeProcID)
        }

        if activeAggregateID != kAudioObjectUnknown {
            _ = hal.destroyAggregateDevice(activeAggregateID)
        }

        if let activeContext {
            activeContext.deinitialize(count: 1)
            activeContext.deallocate()
        }

        levelBox.reset()
        latencySnapshotBox.store(
            ioDeltaFrames: 0,
            sampleRate: 0,
            ioBufferFrames: 0,
            valid: false
        )
    }
}
