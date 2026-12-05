import CoreAudio
import Foundation

/// Thin, type-safe wrapper over Core Audio HAL property queries.
public enum CoreAudioHAL {
    /// Reads the current system default output device ID.
    public static func defaultOutputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw AudioCaptureError.noDefaultOutputDevice
        }
        return deviceID
    }

    /// Reads the current default output device with its UID, human-readable name, nominal sample rate, and transport type.
    public static func defaultOutputDevice() throws -> AudioOutputDevice {
        let deviceID = try defaultOutputDeviceID()
        let uid = try deviceUID(for: deviceID)
        let name = deviceName(for: deviceID)
        let sampleRate = nominalSampleRate(for: deviceID) ?? 0
        let transportType = AudioDeviceTransportType(rawTransportType: deviceTransportType(for: deviceID))
        return AudioOutputDevice(
            id: deviceID,
            uid: uid,
            name: name,
            sampleRate: sampleRate,
            transportType: transportType
        )
    }

    /// Lists all Core Audio device IDs currently registered with the HAL.
    public static func allDeviceIDs() throws -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyDevices",
                status: sizeStatus
            )
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else {
            return []
        }

        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let status = deviceIDs.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyDevices",
                status: status
            )
        }
        let actualCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        return Array(deviceIDs.prefix(actualCount))
    }

    /// Reads the current system default input device ID.
    public static func defaultInputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw AudioCaptureError.noDefaultInputDevice
        }
        return deviceID
    }

    /// Reads the current default input device with its UID, name, input channel count, sample rate, and transport type.
    public static func defaultInputDevice() throws -> AudioInputDevice {
        let deviceID = try defaultInputDeviceID()
        return try inputDevice(for: deviceID, isDefault: true)
    }

    /// Builds an `AudioInputDevice` snapshot for a specific Core Audio device ID.
    public static func inputDevice(
        for deviceID: AudioDeviceID,
        isDefault: Bool = false
    ) throws -> AudioInputDevice {
        let channels = inputChannelCount(for: deviceID)
        guard channels > 0 else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyStreamConfiguration",
                status: kAudioHardwareBadDeviceError
            )
        }
        let uid = try deviceUID(for: deviceID)
        let name = deviceName(for: deviceID, fallback: "Unknown Input Device")
        let sampleRate = nominalSampleRate(for: deviceID) ?? 0
        let transportType = AudioDeviceTransportType(rawTransportType: deviceTransportType(for: deviceID))
        return AudioInputDevice(
            id: deviceID,
            uid: uid,
            name: name,
            inputChannelCount: channels,
            sampleRate: sampleRate,
            transportType: transportType,
            isDefault: isDefault
        )
    }

    /// Lists all active audio input devices sorted deterministically with the default input device first.
    public static func inputDevices() throws -> [AudioInputDevice] {
        try AudioInputDeviceCatalog.fetchInputDevices()
    }

    /// Reads the transport type (`kAudioDevicePropertyTransportType`) of an audio device.
    public static func deviceTransportType(for deviceID: AudioDeviceID) -> UInt32? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
    }

    /// Reads the total number of input channels available on an audio device.
    public static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        streamConfigurationChannelCounts(for: deviceID, scope: kAudioDevicePropertyScopeInput)
            .reduce(0, +)
    }

    /// Reads the total number of output channels available on an audio device.
    public static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        streamConfigurationChannelCounts(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
            .reduce(0, +)
    }

    /// Reads the nominal sample rate of an audio device in Hz.
    public static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            as: Float64.self
        )
    }

    /// Returns whether an audio device is currently alive and connected.
    public static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        let flag = readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Reads the persistent UID of an audio device.
    public static func deviceUID(for deviceID: AudioDeviceID) throws -> String {
        guard
            let uid = readCFStringProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyDeviceUID,
                scope: kAudioObjectPropertyScopeGlobal
            )
        else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyDeviceUID",
                status: kAudioHardwareUnknownPropertyError
            )
        }
        return uid
    }

    /// Reads the human-readable name of an audio device.
    public static func deviceName(
        for deviceID: AudioDeviceID,
        fallback: String = "Unknown Output Device"
    ) -> String {
        let name = readCFStringProperty(
            objectID: deviceID,
            selector: kAudioObjectPropertyName,
            scope: kAudioObjectPropertyScopeGlobal
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else {
            return fallback
        }
        return name
    }

    /// Lists all Core Audio process object IDs registered with the HAL.
    public static func processObjectList() throws -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyProcessObjectList",
                status: sizeStatus
            )
        }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else {
            return []
        }

        var objectIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = objectIDs.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioHardwarePropertyProcessObjectList",
                status: status
            )
        }
        let actualCount = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        return Array(objectIDs.prefix(actualCount))
    }

    /// Translates a Unix PID to its Core Audio process `AudioObjectID`, if registered.
    public static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutablePID = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else {
            return nil
        }
        return objectID
    }

    /// Reads the PID of a Core Audio process object.
    public static func processPID(for objectID: AudioObjectID) -> pid_t? {
        readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyPID,
            scope: kAudioObjectPropertyScopeGlobal,
            as: pid_t.self
        )
    }

    /// Reads the bundle identifier of a Core Audio process object, if available.
    public static func processBundleID(for objectID: AudioObjectID) -> String? {
        let value = readCFStringProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyBundleID,
            scope: kAudioObjectPropertyScopeGlobal
        )
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Returns whether a Core Audio process object is running any audio I/O.
    public static func processIsRunning(for objectID: AudioObjectID) -> Bool {
        let flag = readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyIsRunning,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Returns whether a Core Audio process object is actively producing output audio.
    public static func processIsRunningOutput(for objectID: AudioObjectID) -> Bool {
        let flag = readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyIsRunningOutput,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Reads the UID of a Process Tap object.
    public static func tapUID(for tapID: AudioObjectID) throws -> String {
        guard
            let uid = readCFStringProperty(
                objectID: tapID,
                selector: kAudioTapPropertyUID,
                scope: kAudioObjectPropertyScopeGlobal
            )
        else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioTapPropertyUID",
                status: kAudioHardwareUnknownPropertyError
            )
        }
        return uid
    }

    /// Reads the audio stream basic description of a Process Tap object.
    public static func tapFormat(for tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioTapPropertyFormat",
                status: status
            )
        }
        return format
    }

    /// Reads the channel count of each `AudioBuffer` in a device's stream configuration for a given scope.
    public static func streamConfigurationChannelCounts(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> [Int] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize > 0 else {
            return []
        }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer {
            rawPointer.deallocate()
        }

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPointer)
        guard status == noErr else {
            return []
        }

        let bufferListPointer = rawPointer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        var channelCounts: [Int] = []
        channelCounts.reserveCapacity(buffers.count)
        for buffer in buffers {
            channelCounts.append(Int(buffer.mNumberChannels))
        }
        return channelCounts
    }

    /// Reads the virtual stream format of a device in the given scope.
    public static func deviceStreamFormat(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyStreamFormat",
                status: status
            )
        }
        return format
    }

    /// Reads all stream object IDs belonging to a device in the specified scope.
    public static func streamIDs(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else {
            return []
        }
        var ids = [AudioStreamID](repeating: kAudioObjectUnknown, count: count)
        let status = ids.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, baseAddress)
        }
        guard status == noErr else {
            return []
        }
        let actualCount = Int(dataSize) / MemoryLayout<AudioStreamID>.size
        return Array(ids.prefix(actualCount))
    }

    /// Reads the virtual `AudioStreamBasicDescription` of a specific stream.
    public static func streamVirtualFormat(for streamID: AudioStreamID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioStreamPropertyVirtualFormat",
                status: status
            )
        }
        return format
    }

    // MARK: - Latency Properties

    /// Reads the active I/O buffer size in frames (`kAudioDevicePropertyBufferFrameSize`).
    public static func bufferFrameSize(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: scope,
            as: UInt32.self
        )
    }

    /// Converts a Core Audio `AudioValueRange` (`kAudioDevicePropertyBufferFrameSizeRange`) into a
    /// valid integer `ClosedRange<UInt32>`, returning `nil` for invalid or empty ranges.
    public static func normalizedBufferFrameSizeRange(
        from valueRange: AudioValueRange
    ) -> ClosedRange<UInt32>? {
        guard valueRange.mMinimum.isFinite,
            valueRange.mMaximum.isFinite,
            valueRange.mMinimum > 0,
            valueRange.mMaximum >= valueRange.mMinimum
        else {
            return nil
        }

        let maxAllowed = Double(UInt32.max)
        guard valueRange.mMinimum <= maxAllowed else {
            return nil
        }

        let lowerDouble = max(1.0, min(valueRange.mMinimum.rounded(.up), maxAllowed))
        let upperDouble = max(1.0, min(valueRange.mMaximum.rounded(.down), maxAllowed))
        guard lowerDouble <= upperDouble else {
            return nil
        }

        return UInt32(lowerDouble)...UInt32(upperDouble)
    }

    /// Clamps `requestedFrameSize` into `range` when available, enforcing a minimum of `1` frame.
    public static func clampedBufferFrameSize(
        _ requestedFrameSize: UInt32,
        within range: ClosedRange<UInt32>?
    ) -> UInt32 {
        if let range {
            return min(max(requestedFrameSize, range.lowerBound), range.upperBound)
        }
        return max(1, requestedFrameSize)
    }

    /// Reads the supported I/O buffer size range (`kAudioDevicePropertyBufferFrameSizeRange`).
    public static func bufferFrameSizeRange(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> ClosedRange<UInt32>? {
        guard
            let rawRange = readPODProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyBufferFrameSizeRange,
                scope: scope,
                as: AudioValueRange.self
            )
        else {
            return nil
        }
        return normalizedBufferFrameSizeRange(from: rawRange)
    }

    /// Returns whether `kAudioDevicePropertyBufferFrameSize` can be written on `deviceID`.
    public static func isBufferFrameSizeSettable(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    /// Applies `requestedFrameSize` to `kAudioDevicePropertyBufferFrameSize`, clamping safely into
    /// the device's supported `bufferFrameSizeRange` when reported, and returns the resulting active
    /// frame size.
    @discardableResult
    public static func setBufferFrameSize(
        _ requestedFrameSize: UInt32,
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        let supportedRange: ClosedRange<UInt32>?
        if let directRange = bufferFrameSizeRange(for: deviceID, scope: scope) {
            supportedRange = directRange
        } else if scope == kAudioObjectPropertyScopeGlobal {
            supportedRange =
                bufferFrameSizeRange(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
                ?? bufferFrameSizeRange(for: deviceID, scope: kAudioDevicePropertyScopeInput)
        } else {
            supportedRange = nil
        }

        if requestedFrameSize == 0, supportedRange == nil {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyBufferFrameSize",
                status: OSStatus(kAudioHardwareIllegalOperationError)
            )
        }

        var targetFrameSize = clampedBufferFrameSize(requestedFrameSize, within: supportedRange)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &targetFrameSize)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyBufferFrameSize",
                status: status
            )
        }

        return bufferFrameSize(for: deviceID, scope: scope)
            ?? bufferFrameSize(for: deviceID, scope: kAudioObjectPropertyScopeGlobal)
            ?? targetFrameSize
    }

    /// Applies an `InputMonitorBufferSize` preset (`64` / `128` / `256` / `512` frames), safely
    /// clamped into the device's supported range, and returns the resulting active frame size.
    @discardableResult
    public static func setBufferFrameSize(
        _ bufferSize: InputMonitorBufferSize,
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        try setBufferFrameSize(bufferSize.rawValue, for: deviceID, scope: scope)
    }

    /// Reads the device-level latency in frames (`kAudioDevicePropertyLatency`) for the given scope.
    public static func deviceLatency(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: scope,
            as: UInt32.self
        )
    }

    /// Reads the device safety offset in frames (`kAudioDevicePropertySafetyOffset`) for the given scope.
    public static func safetyOffset(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: scope,
            as: UInt32.self
        )
    }

    /// Reads the stream-level latency in frames (`kAudioStreamPropertyLatency`) for a specific stream.
    public static func streamLatency(for streamID: AudioStreamID) -> UInt32? {
        readPODProperty(
            objectID: streamID,
            selector: kAudioStreamPropertyLatency,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
    }

    /// Reads the maximum stream latency in frames across all streams of `deviceID` in `scope`.
    public static func maxStreamLatency(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> UInt32 {
        let streams = streamIDs(for: deviceID, scope: scope)
        var maximum: UInt32 = 0
        for streamID in streams {
            if let latency = streamLatency(for: streamID), latency > maximum {
                maximum = latency
            }
        }
        return maximum
    }

    /// Collects the HAL latency and buffering properties for `deviceID`.
    public static func deviceLatencyInfo(
        for deviceID: AudioDeviceID,
        fallbackSampleRate: Double = 0
    ) -> CoreAudioDeviceLatencyInfo {
        let rate = nominalSampleRate(for: deviceID) ?? fallbackSampleRate
        let bufferFrames =
            bufferFrameSize(for: deviceID, scope: kAudioObjectPropertyScopeGlobal)
            ?? bufferFrameSize(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
            ?? 0
        let inDeviceLat = deviceLatency(for: deviceID, scope: kAudioDevicePropertyScopeInput) ?? 0
        let inSafety = safetyOffset(for: deviceID, scope: kAudioDevicePropertyScopeInput) ?? 0
        let inStreamLat = maxStreamLatency(for: deviceID, scope: kAudioDevicePropertyScopeInput)
        let outDeviceLat = deviceLatency(for: deviceID, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let outSafety = safetyOffset(for: deviceID, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let outStreamLat = maxStreamLatency(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
        return CoreAudioDeviceLatencyInfo(
            sampleRate: rate,
            bufferFrameSize: bufferFrames,
            inputDeviceLatency: inDeviceLat,
            inputSafetyOffset: inSafety,
            inputStreamLatency: inStreamLat,
            outputDeviceLatency: outDeviceLat,
            outputSafetyOffset: outSafety,
            outputStreamLatency: outStreamLat
        )
    }

    // MARK: - Private Helpers

    private static func readCFStringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanagedString) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let cfString = unmanagedString?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }

    private static func readPODProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        as type: T.Type
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer {
            pointer.deallocate()
        }
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        guard status == noErr else {
            return nil
        }
        return pointer.pointee
    }
}
