import CoreAudio
import Testing
@testable import NotchSub

@Suite struct OutputRouteTests {
    @Test func builtInSpeakersNeedHeadphonesHint() {
        #expect(OutputRoute.isBuiltInSpeaker(transportType: kAudioDeviceTransportTypeBuiltIn, dataSource: OutputRoute.internalSpeakerSource))
        #expect(OutputRoute.isBuiltInSpeaker(transportType: kAudioDeviceTransportTypeBuiltIn, dataSource: nil))
    }

    @Test func headphonesAndExternalDevicesDoNot() {
        #expect(!OutputRoute.isBuiltInSpeaker(transportType: kAudioDeviceTransportTypeBuiltIn, dataSource: OutputRoute.headphonesSource))
        #expect(!OutputRoute.isBuiltInSpeaker(transportType: kAudioDeviceTransportTypeBluetooth, dataSource: nil))
        #expect(!OutputRoute.isBuiltInSpeaker(transportType: kAudioDeviceTransportTypeUSB, dataSource: nil))
        #expect(!OutputRoute.isBuiltInSpeaker(transportType: nil, dataSource: nil))
    }
}
