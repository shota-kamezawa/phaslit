import CoreAudio
import Testing
@testable import PhaslitAudio

@Suite("AggregateDeviceConfiguration Tests")
struct AggregateDeviceConfigurationTests {
    @Test("Produces private non-stacked aggregate device description with auto-start tap and drift compensation")
    func makeDescriptionContainsRequiredKeys() {
        let description = AggregateDeviceConfiguration.makeDescription(
            name: "Test Aggregate",
            uid: "dev.phaslit.test.agg",
            outputDeviceUID: "BuiltInSpeakerDevice",
            tapUID: "tap-uuid-1234"
        )

        #expect(description[kAudioAggregateDeviceNameKey] as? String == "Test Aggregate")
        #expect(description[kAudioAggregateDeviceUIDKey] as? String == "dev.phaslit.test.agg")
        #expect(description[kAudioAggregateDeviceMainSubDeviceKey] as? String == "BuiltInSpeakerDevice")
        #expect(description[kAudioAggregateDeviceClockDeviceKey] as? String == "BuiltInSpeakerDevice")
        #expect(description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(description[kAudioAggregateDeviceIsStackedKey] as? Bool == false)
        #expect(description[kAudioAggregateDeviceTapAutoStartKey] as? Bool == true)

        let subDevices = description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        #expect(subDevices?.count == 1)
        #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == "BuiltInSpeakerDevice")

        let taps = description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(taps?.count == 1)
        #expect(taps?.first?[kAudioSubTapUIDKey] as? String == "tap-uuid-1234")
        #expect(taps?.first?[kAudioSubTapDriftCompensationKey] as? Bool == true)
    }
}
