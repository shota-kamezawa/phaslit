import CoreAudio
import Testing

@testable import PhaslitCoreAudioHAL

@Suite("AggregateDeviceConfiguration Tests")
struct AggregateDeviceConfigurationTests {
    @Test("Produces private non-stacked aggregate device description with auto-start tap and drift compensation")
    func makeDescriptionContainsRequiredKeys() {
        let description = AggregateDeviceConfiguration.makeDescription(
            name: "Test Aggregate",
            uid: "io.github.shota-kamezawa.phaslit.test.agg",
            outputDeviceUID: "BuiltInSpeakerDevice",
            tapUID: "tap-uuid-1234"
        )

        #expect(description[kAudioAggregateDeviceNameKey] as? String == "Test Aggregate")
        #expect(description[kAudioAggregateDeviceUIDKey] as? String == "io.github.shota-kamezawa.phaslit.test.agg")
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

    @Test("Default aggregate device UID uses io.github.shota-kamezawa.phaslit prefix")
    func defaultUIDUsesExpectedPrefix() throws {
        let description = AggregateDeviceConfiguration.makeDescription(
            outputDeviceUID: "BuiltInSpeakerDevice",
            tapUID: "tap-uuid-5678"
        )
        let uid = try #require(description[kAudioAggregateDeviceUIDKey] as? String)
        #expect(uid.hasPrefix("io.github.shota-kamezawa.phaslit.aggregate."))
    }

    @Test("Input monitor aggregate description sets output clock master and input drift compensation")
    func inputMonitorDescriptionContainsRequiredKeys() throws {
        let description = AggregateDeviceConfiguration.makeInputMonitorDescription(
            name: "Test Input Monitor Aggregate",
            uid: "io.github.shota-kamezawa.phaslit.input-monitor.test",
            inputDeviceUID: "USBGuitarInterfaceUID",
            outputDeviceUID: "BuiltInHeadphonesUID"
        )

        #expect(description[kAudioAggregateDeviceNameKey] as? String == "Test Input Monitor Aggregate")
        #expect(
            description[kAudioAggregateDeviceUIDKey] as? String
                == "io.github.shota-kamezawa.phaslit.input-monitor.test"
        )
        #expect(description[kAudioAggregateDeviceMainSubDeviceKey] as? String == "BuiltInHeadphonesUID")
        #expect(description[kAudioAggregateDeviceClockDeviceKey] as? String == "BuiltInHeadphonesUID")
        #expect(description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(description[kAudioAggregateDeviceIsStackedKey] as? Bool == false)
        #expect(description[kAudioAggregateDeviceTapListKey] == nil)
        #expect(description[kAudioAggregateDeviceTapAutoStartKey] == nil)

        let subDevices = try #require(description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])
        #expect(subDevices.count == 2)
        #expect(subDevices[0][kAudioSubDeviceUIDKey] as? String == "BuiltInHeadphonesUID")
        #expect(subDevices[0][kAudioSubDeviceDriftCompensationKey] as? Bool == false)
        #expect(subDevices[1][kAudioSubDeviceUIDKey] as? String == "USBGuitarInterfaceUID")
        #expect(subDevices[1][kAudioSubDeviceDriftCompensationKey] as? Bool == true)
    }

    @Test("Input monitor aggregate description avoids duplicate sub-device when input and output UIDs match")
    func inputMonitorDescriptionDeduplicatesMatchingUIDs() throws {
        #expect(
            !AggregateDeviceConfiguration.requiresAggregateDevice(
                inputDeviceUID: "USBInterfaceUID",
                outputDeviceUID: "USBInterfaceUID"
            )
        )
        #expect(
            AggregateDeviceConfiguration.requiresAggregateDevice(
                inputDeviceUID: "USBInterfaceUID",
                outputDeviceUID: "BuiltInSpeakerUID"
            )
        )

        let description = AggregateDeviceConfiguration.makeInputMonitorDescription(
            inputDeviceUID: "USBInterfaceUID",
            outputDeviceUID: "USBInterfaceUID"
        )
        let subDevices = try #require(description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])
        #expect(subDevices.count == 1)
        #expect(subDevices[0][kAudioSubDeviceUIDKey] as? String == "USBInterfaceUID")
        #expect(subDevices[0][kAudioSubDeviceDriftCompensationKey] as? Bool == false)
    }

    @Test("Default input monitor aggregate UID uses reserved prefix and is excluded by AudioInputDeviceCatalog")
    func defaultInputMonitorUIDExcludedFromDeviceCatalog() throws {
        let description = AggregateDeviceConfiguration.makeInputMonitorDescription(
            inputDeviceUID: "USBInterfaceUID",
            outputDeviceUID: "BuiltInHeadphonesUID"
        )
        let aggregateUID = try #require(description[kAudioAggregateDeviceUIDKey] as? String)
        #expect(aggregateUID.hasPrefix(AggregateDeviceConfiguration.uidPrefix))
        #expect(aggregateUID.hasPrefix(AggregateDeviceConfiguration.inputMonitorAggregateUIDPrefix))

        let descriptors: [RawAudioInputDeviceDescriptor] = [
            RawAudioInputDeviceDescriptor(
                id: 100,
                uid: "USBInterfaceUID",
                name: "USB Guitar Interface",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .usb,
                isAlive: true
            ),
            RawAudioInputDeviceDescriptor(
                id: 101,
                uid: aggregateUID,
                name: "Phaslit Input Monitor Aggregate Device",
                inputChannelCount: 2,
                sampleRate: 48_000,
                transportType: .aggregate,
                isAlive: true
            ),
        ]

        let visibleDevices = AudioInputDeviceCatalog.buildDeviceList(
            from: descriptors,
            defaultDeviceID: 100
        )
        #expect(visibleDevices.count == 1)
        #expect(visibleDevices.first?.uid == "USBInterfaceUID")
    }
}
