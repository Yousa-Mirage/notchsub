import AVFoundation
import Foundation

/// Microphone permission (Privacy & Security → Microphone).
enum MicrophonePermission: Equatable, Sendable {
    case undetermined
    case denied
    case granted

    static var current: MicrophonePermission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }

    /// Shows the system prompt if the user hasn't decided yet; returns whether access is granted.
    static func request() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Turns on "Transcribe my microphone" if access is granted, asking for it first if the user hasn't decided
    /// yet. The setting only becomes `true` with access, so the pipeline never starts the microphone without it.
    /// Returns the permission afterwards.
    @MainActor
    static func enableTranscription(_ settings: AppSettings) async -> MicrophonePermission {
        if current == .undetermined { _ = await request() }
        let permission = current
        if permission == .granted { settings.transcribeMicrophone = true }
        return permission
    }

    /// System Settings → Privacy & Security → Microphone.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
}

enum MicrophoneCaptureError: LocalizedError {
    case noInputDevice

    var errorDescription: String? {
        switch self {
        case .noInputDevice: String(localized: "No microphone found")
        }
    }
}

/// Captures the default microphone with the system's voice processing (echo cancellation and noise suppression),
/// converted to 16 kHz mono Float32 like `SystemAudioCapture`.
///
/// Start it only after microphone permission is granted (`MicrophonePermission`): starting the engine without
/// permission would show the system prompt.
final class MicrophoneCapture: @unchecked Sendable {
    /// Called on the audio tap thread.
    var onSamples: (([Float]) -> Void)?
    /// RMS level (0...1), called on the audio tap thread.
    var onLevel: ((Float) -> Void)?
    /// The engine restarted after an audio configuration change (e.g. another microphone or output device);
    /// the sample stream has a gap. Called on an internal queue.
    var onRestart: (() -> Void)?
    /// Restarting after a configuration change failed. Called on an internal queue.
    var onError: ((String) -> Void)?

    /// Serializes start, stop and configuration-change restarts.
    private let queue = DispatchQueue(label: "notchsub.microphone")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// Whether the caller wants the microphone running (a configuration change restarts it only then).
    private var wanted = false
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: SystemAudioCapture.targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    deinit {
        stopEngine()
    }

    func start() throws {
        try queue.sync {
            guard !wanted else { return }
            try startEngine()
            wanted = true
        }
    }

    func stop() {
        queue.sync {
            wanted = false
            stopEngine()
        }
    }

    // MARK: - Engine

    private func startEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            // System echo cancellation: removes what the Mac plays from the microphone signal.
            try input.setVoiceProcessingEnabled(true)
            // Voice processing lowers ("ducks") other audio by default, which would turn the meeting down. Keep it minimal.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)

            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw MicrophoneCaptureError.noInputDevice }
            // With voice processing the first channel carries the processed voice; any further channels are not mixed in.
            let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)!
            guard let converter = AVAudioConverter(from: mono, to: outputFormat) else { throw MicrophoneCaptureError.noInputDevice }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                self?.process(buffer, mono: mono, converter: converter)
            }
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async { self?.restartAfterConfigurationChange() }
        }
    }

    private func stopEngine() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    private func restartAfterConfigurationChange() {
        guard wanted else { return }
        stopEngine()
        do {
            try startEngine()
            onRestart?()
        } catch {
            wanted = false
            onError?(String(localized: "The microphone stopped: \(error.localizedDescription)"))
        }
    }

    // MARK: - Processing

    private func process(_ buffer: AVAudioPCMBuffer, mono: AVAudioFormat, converter: AVAudioConverter) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0, let monoBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        monoBuffer.frameLength = AVAudioFrameCount(frames)
        let source = channels[0]
        let out = monoBuffer.floatChannelData![0]
        // Interleaved input keeps the first channel every `stride` samples.
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        var sumSquares: Float = 0
        for i in 0 ..< frames {
            let sample = source[i * stride]
            out[i] = sample
            sumSquares += sample * sample
        }
        onLevel?(sqrt(sumSquares / Float(frames)))

        let ratio = outputFormat.sampleRate / mono.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return monoBuffer
        }
        guard error == nil, converted.frameLength > 0 else { return }
        onSamples?(Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength))))
    }
}
