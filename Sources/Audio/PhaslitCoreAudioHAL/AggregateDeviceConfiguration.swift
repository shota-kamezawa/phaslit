import CoreAudio
import Foundation

/// Builds Core Audio Private Aggregate Device description dictionaries for Process Tap capture
/// and cross-device hardware input monitoring.
package enum AggregateDeviceConfiguration {
    /// Common UID prefix for all Phaslit-managed temporary Private Aggregate Devices.
    ///
    /// Matches `AudioInputDeviceCatalog.defaultExcludedUIDPrefixes` so temporary aggregate devices
    /// are automatically excluded from user-facing input device lists.
    package static let uidPrefix = "io.github.shota-kamezawa.phaslit."
    /// UID prefix used for temporary Process Tap aggregate devices.
    package static let processTapAggregateUIDPrefix = "\(uidPrefix)aggregate."
    /// UID prefix used for temporary cross-device input monitoring aggregate devices.
    package static let inputMonitorAggregateUIDPrefix = "\(uidPrefix)input-monitor.aggregate."

    /// Returns `true` when monitoring requires a Private Aggregate Device because the input and
    /// output hardware devices differ.
    package static func requiresAggregateDevice(
        inputDeviceUID: String,
        outputDeviceUID: String
    ) -> Bool {
        inputDeviceUID != outputDeviceUID
    }

    /// Creates an Aggregate Device description suitable for routing a Core Audio Process Tap to an output device.
    ///
    /// - Parameters:
    ///   - name: Human-readable device name.
    ///   - uid: Unique identifier for the temporary private aggregate device.
    ///   - outputDeviceUID: UID of the target hardware output device (used as main sub-device and clock master).
    ///   - tapUID: UID of the Core Audio Process Tap providing the input stream.
    package static func makeDescription(
        name: String = "Phaslit Aggregate Device",
        uid: String = "\(AggregateDeviceConfiguration.processTapAggregateUIDPrefix)\(UUID().uuidString)",
        outputDeviceUID: String,
        tapUID: String
    ) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceClockDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputDeviceUID
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUID,
                ]
            ],
        ]
    }

    /// Creates a Private Aggregate Device description combining a hardware input device and a
    /// distinct hardware output device for low-latency input monitoring.
    ///
    /// The output device is configured as both main sub-device and clock master, while the input
    /// sub-device enables drift compensation (`kAudioSubDeviceDriftCompensationKey: true`) to
    /// prevent clock drift and buffer glitches between independent hardware clocks.
    ///
    /// - Parameters:
    ///   - name: Human-readable device name.
    ///   - uid: Unique identifier for the temporary private aggregate device (must carry `uidPrefix`).
    ///   - inputDeviceUID: UID of the hardware input device to monitor.
    ///   - outputDeviceUID: UID of the hardware output device (main sub-device and clock master).
    package static func makeInputMonitorDescription(
        name: String = "Phaslit Input Monitor Aggregate Device",
        uid: String = "\(AggregateDeviceConfiguration.inputMonitorAggregateUIDPrefix)\(UUID().uuidString)",
        inputDeviceUID: String,
        outputDeviceUID: String
    ) -> [String: Any] {
        var subDevices: [[String: Any]] = [
            [
                kAudioSubDeviceUIDKey: outputDeviceUID,
                kAudioSubDeviceDriftCompensationKey: false,
            ]
        ]

        if inputDeviceUID != outputDeviceUID {
            subDevices.append(
                [
                    kAudioSubDeviceUIDKey: inputDeviceUID,
                    kAudioSubDeviceDriftCompensationKey: true,
                ]
            )
        }

        return [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceClockDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
        ]
    }
}
