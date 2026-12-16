import AVFoundation
import Foundation

/// Encodes the 16 kHz mono audio captured while listening into an AAC archive as it is recorded.
///
/// Uses ADTS (`.aac`) rather than `.m4a`: m4a writes its index on close, so after a crash the whole file is unreadable;
/// ADTS carries a header on every frame, so the part already written stays playable after an abnormal exit.
/// The cost is about 0.13 s of extra encoder delay at the start of the decoded audio, which is negligible when replaying a meeting.
///
/// Encoding runs on its own serial queue and does not occupy the audio capture queue. Can be called from any thread.
final class SessionAudioWriter: @unchecked Sendable {
    static let fileExtension = "aac"
    static let bitRate = 32_000

    let url: URL
    private let queue = DispatchQueue(label: "notchsub.audio-archive", qos: .utility)
    // The state below is accessed only on `queue`.
    private var file: AVAudioFile?
    private var failed = false

    /// Called once when a write fails (on the encoding queue).
    var onError: (@Sendable (String) -> Void)?

    init(url: URL, sampleRate: Double = SystemAudioCapture.targetSampleRate) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.bitRate,
        ]
        file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let file, !failed else { return }
            let format = file.processingFormat
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0]
            else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
            do {
                try file.write(from: buffer)
            } catch {
                failed = true
                onError?(String(localized: "Couldn’t save the meeting audio: \(error.localizedDescription)"))
            }
        }
    }

    /// Finishes writing the queued audio and closes the file; `completion` is called on the encoding queue.
    func close(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            file?.close()
            file = nil
            completion?()
        }
    }

    /// Closes and waits for completion (for tests and self-tests).
    func finish() async {
        await withCheckedContinuation { continuation in
            close { continuation.resume() }
        }
    }
}
