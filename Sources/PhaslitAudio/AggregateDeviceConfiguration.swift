import CoreAudio
import Foundation

/// Builds Core Audio Aggregate Device description dictionaries combining an output sub-device and a process tap.
public enum AggregateDeviceConfiguration {
    /// Creates an Aggregate Device description suitable for routing a Core Audio Process Tap to an output device.
    ///
    /// - Parameters:
    ///   - name: Human-readable device name.
    ///   - uid: Unique identifier for the temporary private aggregate device.
    ///   - outputDeviceUID: UID of the target hardware output device (used as main sub-device and clock master).
    ///   - tapUID: UID of the Core Audio Process Tap providing the input stream.
    public static func makeDescription(
        name: String = "Phaslit Aggregate Device",
        uid: String = "io.github.shota-kamezawa.phaslit.aggregate.\(UUID().uuidString)",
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
}
