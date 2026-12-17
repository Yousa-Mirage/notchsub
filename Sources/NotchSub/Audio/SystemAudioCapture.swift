import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum AudioCaptureError: LocalizedError {
    case coreAudio(String, OSStatus)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case let .coreAudio(what, status): "\(what) (OSStatus \(status))"
        case .unsupportedFormat: String(localized: "Unsupported audio format")
        }
    }

    /// Core Audio refused because the process lacks permission (`kAudioDevicePermissionsError`).
    var isPermissionDenied: Bool {
        if case let .coreAudio(_, status) = self { return status == kAudioDevicePermissionsError }
        return false
    }
}

/// Captures only the sound the computer plays (all apps), not the microphone.
/// Uses a Core Audio Process Tap (macOS 14.2+) plus a private aggregate device.
/// Output: 16 kHz mono Float32 samples (the format Whisper expects).
final class SystemAudioCapture: @unchecked Sendable {
    static let targetSampleRate: Double = 16_000

    /// Called on the audio processing queue.
    var onSamples: (([Float]) -> Void)?
    /// RMS level (0...1), called on the audio processing queue for every callback (~100 per second).
    /// For the UI, prefer `levelUpdates(maxRate:quantize:)`.
    var onLevel: ((Float) -> Void)?
    /// Called when the default output device changes (e.g. headphones plugged in).
    var onDefaultOutputChanged: (() -> Void)?

    private let queue = DispatchQueue(label: "notchsub.audio", qos: .userInteractive)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// Installed while capturing (see `start()`), so a stopped capture gets no device notifications.
    private var outputListener: AudioObjectPropertyListenerBlock?
    private let levelLock = NSLock()
    /// The subscriber of `levelUpdates`, if any.
    private var levelFeed: (coalescer: LevelCoalescer, continuation: AsyncStream<Float>.Continuation)?

    private(set) var isRunning = false

    init() {}

    deinit {
        stop()
        levelLock.withLock { levelFeed?.continuation.finish() }
    }

    /// The capture level for display, coalesced: at most `maxRate` values per second, only when the (quantized) value
    /// changed, and 0 when the capture stops. Unlike `onLevel`, a consumer can hop to the main actor once per value
    /// instead of once per callback:
    ///
    ///     Task { @MainActor in
    ///         for await level in capture.levelUpdates() { store.level = level }
    ///     }
    ///
    /// There is one subscriber at a time: calling this again finishes the previous stream. `onLevel` keeps working.
    func levelUpdates(
        maxRate: Double = 20,
        quantize: @escaping @Sendable (Float) -> Float = { $0 }
    ) -> AsyncStream<Float> {
        let (stream, continuation) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let coalescer = LevelCoalescer(minimumInterval: 1 / maxRate, quantize: quantize)
        let previous = levelLock.withLock { () -> AsyncStream<Float>.Continuation? in
            defer { levelFeed = (coalescer, continuation) }
            return levelFeed?.continuation
        }
        previous?.finish()
        return stream
    }

    /// Called on the audio queue for every callback.
    private func publishLevel(_ level: Float) {
        onLevel?(level)
        let now = ProcessInfo.processInfo.systemUptime
        levelLock.withLock {
            if let value = levelFeed?.coalescer.offer(level, at: now) { levelFeed?.continuation.yield(value) }
        }
    }

    // MARK: - Start / stop

    func start() throws {
        guard !isRunning else { return }
        do {
            try createTapAndAggregate()
            installOutputListener()
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        removeOutputListener()
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        isRunning = false
        levelLock.withLock {
            if let value = levelFeed?.coalescer.silence() { levelFeed?.continuation.yield(value) }
        }
    }

    private func createTapAndAggregate() throws {
        // Capture all system audio (exclude no process). The microphone is not included.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "NotchSub System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), String(localized: "Couldn’t start listening to system audio"))
        tapID = tap

        var tapFormat = try readTapFormat(tap)
        guard let sourceFormat = AVAudioFormat(streamDescription: &tapFormat),
              sourceFormat.commonFormat == .pcmFormatFloat32
        else { throw AudioCaptureError.unsupportedFormat }

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NotchSub Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ],
            ],
        ]

        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
            String(localized: "Could not create the audio device")
        )
        aggregateID = aggregate

        // The IO block owns the converter and its buffers: an IO block can still run on the audio queue while `stop()`
        // tears the devices down on the main thread, so it must not read state that `stop()` resets.
        guard let processor = TapProcessor(sourceFormat: sourceFormat) else { throw AudioCaptureError.unsupportedFormat }

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { [weak self] _, inInputData, _, _, _ in
                guard let self else { return }
                processor.process(inInputData, level: { self.publishLevel($0) }, samples: { self.onSamples?($0) })
            },
            String(localized: "Could not create the audio handler")
        )
        try check(AudioDeviceStart(aggregate, procID), String(localized: "Could not start audio capture"))
    }

    // MARK: - Core Audio helpers

    private func readTapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), String(localized: "Could not read the audio format"))
        return format
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr else { throw AudioCaptureError.coreAudio(String(localized: "Output device not found"), status) }

        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw AudioCaptureError.coreAudio(String(localized: "Could not read the output device ID"), status) }
        return uid.takeRetainedValue() as String
    }

    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func installOutputListener() {
        guard outputListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onDefaultOutputChanged?()
        }
        var address = Self.defaultOutputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            outputListener = listener
        }
    }

    private func removeOutputListener() {
        guard let listener = outputListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        outputListener = nil
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw AudioCaptureError.coreAudio(message, status) }
    }
}

/// Downmixes the tap's audio to mono, measures its level and resamples it to 16 kHz.
///
/// One instance belongs to the IO block of one capture run and is only used on the audio queue. The converter output
/// buffer is reused across callbacks (its samples are copied out right away); the mono input buffer is not, because
/// the converter may still read the previous input when it asks for the next one.
private final class TapProcessor {
    private let sourceFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var converted: AVAudioPCMBuffer?

    init?(sourceFormat: AVAudioFormat) {
        guard let mono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sourceFormat.sampleRate, channels: 1, interleaved: false
        ),
            let output = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: SystemAudioCapture.targetSampleRate, channels: 1, interleaved: false
            ),
            let converter = AVAudioConverter(from: mono, to: output)
        else { return nil }
        self.sourceFormat = sourceFormat
        monoFormat = mono
        outputFormat = output
        self.converter = converter
    }

    func process(_ bufferList: UnsafePointer<AudioBufferList>, level: (Float) -> Void, samples: ([Float]) -> Void) {
        guard let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, bufferListNoCopy: bufferList, deallocator: nil),
              let channels = input.floatChannelData
        else { return }

        let frames = Int(input.frameLength)
        guard frames > 0, let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        mono.frameLength = AVAudioFrameCount(frames)

        // Downmix the channels to mono.
        let channelCount = Int(sourceFormat.channelCount)
        let out = mono.floatChannelData![0]
        let scale = 1 / Float(channelCount)
        var sumSquares: Float = 0
        if sourceFormat.isInterleaved {
            let data = channels[0]
            for i in 0 ..< frames {
                var sample: Float = 0
                for c in 0 ..< channelCount { sample += data[i * channelCount + c] }
                sample *= scale
                out[i] = sample
                sumSquares += sample * sample
            }
        } else {
            for i in 0 ..< frames {
                var sample: Float = 0
                for c in 0 ..< channelCount { sample += channels[c][i] }
                sample *= scale
                out[i] = sample
                sumSquares += sample * sample
            }
        }
        level(sqrt(sumSquares / Float(frames)))

        // Convert to 16 kHz.
        let capacity = AVAudioFrameCount(Double(frames) * outputFormat.sampleRate / monoFormat.sampleRate) + 64
        if converted.map({ $0.frameCapacity < capacity }) ?? true {
            converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        }
        guard let converted else { return }
        converted.frameLength = 0
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, converted.frameLength > 0 else { return }
        samples(Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength))))
    }
}
