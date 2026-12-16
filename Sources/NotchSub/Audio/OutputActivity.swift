import CoreAudio
import Foundation

/// Which other processes are running audio output, from Core Audio's process objects (macOS 14.2+).
///
/// `kAudioProcessPropertyIsRunningOutput` means the process has an active output stream; it may still be playing
/// silence (meeting apps keep their output running while nobody speaks). The output device's own
/// `kAudioDevicePropertyDeviceIsRunningSomewhere` would not tell other apps apart from NotchSub: the tap's aggregate
/// device has the output device as its clock sub-device and runs it while listening.
enum OutputActivity {
    struct AudioProcess: Equatable, Sendable {
        var pid: pid_t
        var bundleID: String?
        var isRunningOutput: Bool
    }

    /// Whether any process other than NotchSub runs audio output.
    static func isOtherProcessPlaying() -> Bool {
        let ownPID = getpid()
        // Read the cheap flag first; the PID only for processes that run output.
        return processObjects().contains { object in
            uint32(kAudioProcessPropertyIsRunningOutput, of: object) == 1 && pid(of: object) != ownPID
        }
    }

    /// The processes other than NotchSub that run audio output (bundle ID, or "pid N"), for logging.
    static func playingProcessNames() -> [String] {
        let processes = processObjects().map { object in
            AudioProcess(
                pid: pid(of: object) ?? -1,
                bundleID: bundleID(of: object),
                isRunningOutput: uint32(kAudioProcessPropertyIsRunningOutput, of: object) == 1
            )
        }
        return playing(processes, ownPID: getpid()).map { $0.bundleID ?? "pid \($0.pid)" }
    }

    /// The processes that run output, NotchSub excluded (its aggregate device runs the output device too).
    static func playing(_ processes: [AudioProcess], ownPID: pid_t) -> [AudioProcess] {
        processes.filter { $0.isRunningOutput && $0.pid != ownPID }
    }

    // MARK: - Core Audio

    private static func processObjects() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        // The list may have shrunk between the two calls.
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func pid(of object: AudioObjectID) -> pid_t? {
        var address = address(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let id = value.takeRetainedValue() as String
        return id.isEmpty ? nil : id
    }
}
