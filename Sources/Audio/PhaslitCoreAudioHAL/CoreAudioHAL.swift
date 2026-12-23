import CoreAudio
import Foundation

/// Thin, type-safe wrapper over Core Audio HAL property queries.
package enum CoreAudioHAL {
    /// Reads the current system default output device ID.
    package static func defaultOutputDeviceID() throws -> AudioDeviceID {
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

    /// Reads the current default output device with its UID, name, output channel count, sample rate, and transport type.
    package static func defaultOutputDevice() throws -> AudioOutputDevice {
        let deviceID = try defaultOutputDeviceID()
        return try outputDevice(for: deviceID, isDefault: true)
    }

    /// Builds an `AudioOutputDevice` snapshot for a specific Core Audio device ID.
    package static func outputDevice(
        for deviceID: AudioDeviceID,
        isDefault: Bool = false
    ) throws -> AudioOutputDevice {
        try buildOutputDevice(
            id: deviceID,
            isDefault: isDefault,
            outputChannels: outputChannelCount(for: deviceID),
            uidProvider: { try deviceUID(for: deviceID) },
            name: deviceName(for: deviceID, fallback: "Unknown Output Device"),
            sampleRate: nominalSampleRate(for: deviceID),
            transportType: deviceTransportType(for: deviceID)
        )
    }

    internal static func buildOutputDevice(
        id: AudioDeviceID,
        isDefault: Bool,
        outputChannels: Int,
        uidProvider: () throws -> String,
        name: String,
        sampleRate: Double?,
        transportType: UInt32?
    ) throws -> AudioOutputDevice {
        guard outputChannels > 0 else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyStreamConfiguration",
                status: kAudioHardwareBadDeviceError
            )
        }
        let uid = try uidProvider()
        return AudioOutputDevice(
            id: id,
            uid: uid,
            name: name,
            outputChannelCount: outputChannels,
            sampleRate: sampleRate ?? 0,
            transportType: AudioDeviceTransportType(rawTransportType: transportType),
            isDefault: isDefault
        )
    }

    /// Lists all Core Audio device IDs currently registered with the HAL.
    package static func allDeviceIDs() throws -> [AudioDeviceID] {
        try readObjectIDList(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices,
            scope: kAudioObjectPropertyScopeGlobal,
            propertyName: "kAudioHardwarePropertyDevices"
        )
    }

    /// Reads the current system default input device ID.
    package static func defaultInputDeviceID() throws -> AudioDeviceID {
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
    package static func defaultInputDevice() throws -> AudioInputDevice {
        let deviceID = try defaultInputDeviceID()
        return try inputDevice(for: deviceID, isDefault: true)
    }

    /// Builds an `AudioInputDevice` snapshot for a specific Core Audio device ID.
    package static func inputDevice(
        for deviceID: AudioDeviceID,
        isDefault: Bool = false
    ) throws -> AudioInputDevice {
        try buildInputDevice(
            id: deviceID,
            isDefault: isDefault,
            inputChannels: inputChannelCount(for: deviceID),
            uidProvider: { try deviceUID(for: deviceID) },
            name: deviceName(for: deviceID, fallback: "Unknown Input Device"),
            sampleRate: nominalSampleRate(for: deviceID),
            transportType: deviceTransportType(for: deviceID)
        )
    }

    internal static func buildInputDevice(
        id: AudioDeviceID,
        isDefault: Bool,
        inputChannels: Int,
        uidProvider: () throws -> String,
        name: String,
        sampleRate: Double?,
        transportType: UInt32?
    ) throws -> AudioInputDevice {
        guard inputChannels > 0 else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyStreamConfiguration",
                status: kAudioHardwareBadDeviceError
            )
        }
        let uid = try uidProvider()
        return AudioInputDevice(
            id: id,
            uid: uid,
            name: name,
            inputChannelCount: inputChannels,
            sampleRate: sampleRate ?? 0,
            transportType: AudioDeviceTransportType(rawTransportType: transportType),
            isDefault: isDefault
        )
    }

    /// Reads the transport type (`kAudioDevicePropertyTransportType`) of an audio device.
    package static func deviceTransportType(for deviceID: AudioDeviceID) -> UInt32? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
    }

    /// Reads the total number of input channels available on an audio device.
    package static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        streamConfigurationChannelCounts(for: deviceID, scope: kAudioDevicePropertyScopeInput)
            .reduce(0, +)
    }

    /// Reads the total number of output channels available on an audio device.
    package static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        streamConfigurationChannelCounts(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
            .reduce(0, +)
    }

    /// Reads the nominal sample rate of an audio device in Hz.
    package static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            as: Float64.self
        )
    }

    /// Returns whether an audio device is currently alive and connected.
    package static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        let flag = readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Returns whether an audio device is marked hidden by Core Audio (`kAudioDevicePropertyIsHidden`).
    package static func isDeviceHidden(_ deviceID: AudioDeviceID) -> Bool {
        let flag = readPODProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyIsHidden,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Reads the persistent UID of an audio device.
    package static func deviceUID(for deviceID: AudioDeviceID) throws -> String {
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
    package static func deviceName(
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
    package static func processObjectList() throws -> [AudioObjectID] {
        try readObjectIDList(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList,
            scope: kAudioObjectPropertyScopeGlobal,
            propertyName: "kAudioHardwarePropertyProcessObjectList"
        )
    }

    /// Translates a Unix PID to its Core Audio process `AudioObjectID`, if registered.
    package static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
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
    package static func processPID(for objectID: AudioObjectID) -> pid_t? {
        readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyPID,
            scope: kAudioObjectPropertyScopeGlobal,
            as: pid_t.self
        )
    }

    /// Reads the bundle identifier of a Core Audio process object, if available.
    package static func processBundleID(for objectID: AudioObjectID) -> String? {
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
    package static func processIsRunning(for objectID: AudioObjectID) -> Bool {
        let flag = readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyIsRunning,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Returns whether a Core Audio process object is actively producing output audio.
    package static func processIsRunningOutput(for objectID: AudioObjectID) -> Bool {
        let flag = readPODProperty(
            objectID: objectID,
            selector: kAudioProcessPropertyIsRunningOutput,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
        return (flag ?? 0) != 0
    }

    /// Reads the UID of a Process Tap object.
    package static func tapUID(for tapID: AudioObjectID) throws -> String {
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
    package static func tapFormat(for tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        try readStreamBasicDescription(
            objectID: tapID,
            selector: kAudioTapPropertyFormat,
            scope: kAudioObjectPropertyScopeGlobal,
            propertyName: "kAudioTapPropertyFormat"
        )
    }

    /// Reads the channel count of each `AudioBuffer` in a device's stream configuration for a given scope.
    package static func streamConfigurationChannelCounts(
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
    package static func deviceStreamFormat(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) throws -> AudioStreamBasicDescription {
        try readStreamBasicDescription(
            objectID: deviceID,
            selector: kAudioDevicePropertyStreamFormat,
            scope: scope,
            propertyName: "kAudioDevicePropertyStreamFormat"
        )
    }

    /// Reads all stream object IDs belonging to a device in the specified scope.
    package static func streamIDs(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> [AudioStreamID] {
        (try? readObjectIDList(
            objectID: deviceID,
            selector: kAudioDevicePropertyStreams,
            scope: scope,
            propertyName: "kAudioDevicePropertyStreams"
        )) ?? []
    }

    /// Reads the virtual `AudioStreamBasicDescription` of a specific stream.
    package static func streamVirtualFormat(for streamID: AudioStreamID) throws -> AudioStreamBasicDescription {
        try readStreamBasicDescription(
            objectID: streamID,
            selector: kAudioStreamPropertyVirtualFormat,
            scope: kAudioObjectPropertyScopeGlobal,
            propertyName: "kAudioStreamPropertyVirtualFormat"
        )
    }

    // MARK: - Latency Properties

    /// Reads the active I/O buffer size in frames (`kAudioDevicePropertyBufferFrameSize`).
    package static func bufferFrameSize(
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
    package static func normalizedBufferFrameSizeRange(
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
    package static func clampedBufferFrameSize(
        _ requestedFrameSize: UInt32,
        within range: ClosedRange<UInt32>?
    ) -> UInt32 {
        if let range {
            return min(max(requestedFrameSize, range.lowerBound), range.upperBound)
        }
        return max(1, requestedFrameSize)
    }

    /// Reads the supported I/O buffer size range (`kAudioDevicePropertyBufferFrameSizeRange`).
    package static func bufferFrameSizeRange(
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
    package static func isBufferFrameSizeSettable(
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
    package static func setBufferFrameSize(
        _ requestedFrameSize: UInt32,
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        try setBufferFrameSize(
            requestedFrameSize,
            scope: scope,
            readRange: { bufferFrameSizeRange(for: deviceID, scope: $0) },
            writeFrameSize: { target, writeScope in
                var mutableTarget = target
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyBufferFrameSize,
                    mScope: writeScope,
                    mElement: kAudioObjectPropertyElementMain
                )
                let size = UInt32(MemoryLayout<UInt32>.size)
                return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mutableTarget)
            },
            readFrameSize: { bufferFrameSize(for: deviceID, scope: $0) }
        )
    }

    internal static func setBufferFrameSize(
        _ requestedFrameSize: UInt32,
        scope: AudioObjectPropertyScope,
        readRange: (AudioObjectPropertyScope) -> ClosedRange<UInt32>?,
        writeFrameSize: (UInt32, AudioObjectPropertyScope) -> OSStatus,
        readFrameSize: (AudioObjectPropertyScope) -> UInt32?
    ) throws -> UInt32 {
        let supportedRange: ClosedRange<UInt32>?
        if let directRange = readRange(scope) {
            supportedRange = directRange
        } else if scope == kAudioObjectPropertyScopeGlobal {
            supportedRange =
                readRange(kAudioDevicePropertyScopeOutput)
                ?? readRange(kAudioDevicePropertyScopeInput)
        } else {
            supportedRange = nil
        }

        if requestedFrameSize == 0, supportedRange == nil {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyBufferFrameSize",
                status: OSStatus(kAudioHardwareIllegalOperationError)
            )
        }

        let targetFrameSize = clampedBufferFrameSize(requestedFrameSize, within: supportedRange)
        let status = writeFrameSize(targetFrameSize, scope)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(
                property: "kAudioDevicePropertyBufferFrameSize",
                status: status
            )
        }

        return readFrameSize(scope)
            ?? readFrameSize(kAudioObjectPropertyScopeGlobal)
            ?? targetFrameSize
    }

    /// Reads the device-level latency in frames (`kAudioDevicePropertyLatency`) for the given scope.
    package static func deviceLatency(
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
    package static func safetyOffset(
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
    package static func streamLatency(for streamID: AudioStreamID) -> UInt32? {
        readPODProperty(
            objectID: streamID,
            selector: kAudioStreamPropertyLatency,
            scope: kAudioObjectPropertyScopeGlobal,
            as: UInt32.self
        )
    }

    /// Reads the maximum stream latency in frames across all streams of `deviceID` in `scope`.
    package static func maxStreamLatency(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> UInt32 {
        maxStreamLatency(
            streamIDs: streamIDs(for: deviceID, scope: scope),
            readLatency: { streamLatency(for: $0) }
        )
    }

    internal static func maxStreamLatency(
        streamIDs: [AudioStreamID],
        readLatency: (AudioStreamID) -> UInt32?
    ) -> UInt32 {
        var maximum: UInt32 = 0
        for streamID in streamIDs {
            if let latency = readLatency(streamID), latency > maximum {
                maximum = latency
            }
        }
        return maximum
    }

    /// Collects the HAL latency and buffering properties for `deviceID`.
    package static func deviceLatencyInfo(
        for deviceID: AudioDeviceID,
        fallbackSampleRate: Double = 0
    ) -> CoreAudioDeviceLatencyInfo {
        buildDeviceLatencyInfo(
            fallbackSampleRate: fallbackSampleRate,
            nominalSampleRate: nominalSampleRate(for: deviceID),
            globalBufferFrameSize: bufferFrameSize(for: deviceID, scope: kAudioObjectPropertyScopeGlobal),
            outputBufferFrameSize: bufferFrameSize(for: deviceID, scope: kAudioDevicePropertyScopeOutput),
            inputDeviceLatency: deviceLatency(for: deviceID, scope: kAudioDevicePropertyScopeInput),
            inputSafetyOffset: safetyOffset(for: deviceID, scope: kAudioDevicePropertyScopeInput),
            inputStreamLatency: maxStreamLatency(for: deviceID, scope: kAudioDevicePropertyScopeInput),
            outputDeviceLatency: deviceLatency(for: deviceID, scope: kAudioDevicePropertyScopeOutput),
            outputSafetyOffset: safetyOffset(for: deviceID, scope: kAudioDevicePropertyScopeOutput),
            outputStreamLatency: maxStreamLatency(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
        )
    }

    internal static func buildDeviceLatencyInfo(
        fallbackSampleRate: Double,
        nominalSampleRate: Double?,
        globalBufferFrameSize: UInt32?,
        outputBufferFrameSize: UInt32?,
        inputDeviceLatency: UInt32?,
        inputSafetyOffset: UInt32?,
        inputStreamLatency: UInt32,
        outputDeviceLatency: UInt32?,
        outputSafetyOffset: UInt32?,
        outputStreamLatency: UInt32
    ) -> CoreAudioDeviceLatencyInfo {
        CoreAudioDeviceLatencyInfo(
            sampleRate: nominalSampleRate ?? fallbackSampleRate,
            bufferFrameSize: globalBufferFrameSize ?? outputBufferFrameSize ?? 0,
            inputDeviceLatency: inputDeviceLatency ?? 0,
            inputSafetyOffset: inputSafetyOffset ?? 0,
            inputStreamLatency: inputStreamLatency,
            outputDeviceLatency: outputDeviceLatency ?? 0,
            outputSafetyOffset: outputSafetyOffset ?? 0,
            outputStreamLatency: outputStreamLatency
        )
    }

    // MARK: - Private Helpers

    private static func readObjectIDList<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        propertyName: String
    ) throws -> [T] where T: FixedWidthInteger {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(property: propertyName, status: sizeStatus)
        }
        let count = Int(dataSize) / MemoryLayout<T>.size
        guard count > 0 else {
            return []
        }

        var items = [T](repeating: 0, count: count)
        let status = items.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, baseAddress)
        }
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(property: propertyName, status: status)
        }
        let actualCount = Int(dataSize) / MemoryLayout<T>.size
        return Array(items.prefix(actualCount))
    }

    private static func readStreamBasicDescription(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        propertyName: String
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw AudioCaptureError.devicePropertyUnavailable(property: propertyName, status: status)
        }
        return format
    }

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
