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

    /// Reads the current default output device with its UID, human-readable name, and nominal sample rate.
    public static func defaultOutputDevice() throws -> AudioOutputDevice {
        let deviceID = try defaultOutputDeviceID()
        let uid = try deviceUID(for: deviceID)
        let name = deviceName(for: deviceID)
        let sampleRate = nominalSampleRate(for: deviceID) ?? 0
        return AudioOutputDevice(id: deviceID, uid: uid, name: name, sampleRate: sampleRate)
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
    public static func deviceName(for deviceID: AudioDeviceID) -> String {
        readCFStringProperty(
            objectID: deviceID,
            selector: kAudioObjectPropertyName,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? "Unknown Output Device"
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
