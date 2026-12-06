import CoreAudio
import Foundation

/// Metadata describing an audio output device.
package struct AudioOutputDevice: Equatable, Sendable {
    package let id: AudioDeviceID
    package let uid: String
    package let name: String
    package let sampleRate: Double
    package let transportType: AudioDeviceTransportType

    package init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        sampleRate: Double = 0,
        transportType: AudioDeviceTransportType = .other
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.transportType = transportType
    }
}
