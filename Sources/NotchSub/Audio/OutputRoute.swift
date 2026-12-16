import CoreAudio
import Foundation

/// Where the Mac currently plays audio. With the built-in speakers, the microphone hears the other side of a meeting
/// (echo cancellation removes most, not all of it), so the "me" channel suggests headphones.
enum OutputRoute {
    /// Data source codes of built-in output devices.
    static let internalSpeakerSource: UInt32 = 0x6973_706B // 'ispk'
    static let headphonesSource: UInt32 = 0x6864_706E // 'hdpn'

    /// Whether a device with this transport type and data source plays through the Mac's own speakers.
    /// Built-in devices that report no data source are treated as speakers.
    static func isBuiltInSpeaker(transportType: UInt32?, dataSource: UInt32?) -> Bool {
        guard transportType == kAudioDeviceTransportTypeBuiltIn else { return false }
        return dataSource != headphonesSource
    }

    /// Whether the current default output device is the built-in speakers.
    static func isUsingBuiltInSpeakers() -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        return isBuiltInSpeaker(
            transportType: property(kAudioDevicePropertyTransportType, of: device, scope: kAudioObjectPropertyScopeGlobal),
            dataSource: property(kAudioDevicePropertyDataSource, of: device, scope: kAudioDevicePropertyScopeOutput)
        )
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        let device: UInt32? = property(
            kAudioHardwarePropertyDefaultOutputDevice,
            of: AudioObjectID(kAudioObjectSystemObject),
            scope: kAudioObjectPropertyScopeGlobal
        )
        return device.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    private static func property(
        _ selector: AudioObjectPropertySelector,
        of object: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
