import AVFoundation
import Foundation

/// 把收听时的 16 kHz 单声道音频边录边编码成 AAC 存档。
///
/// 用 ADTS（`.aac`）而不是 `.m4a`：m4a 要在关闭时写入索引，崩溃后整个文件读不出来；
/// ADTS 每帧自带帧头，异常退出时已写入的部分仍能播放。
/// 代价是解码出的音频比实际开头多约 0.13 s 的编码器延迟，回放会议时可以忽略。
///
/// 编码在自己的串行队列上进行，不占用音频采集队列。可以在任意线程调用。
final class SessionAudioWriter: @unchecked Sendable {
    static let fileExtension = "aac"
    static let bitRate = 32_000

    let url: URL
    private let queue = DispatchQueue(label: "notchsub.audio-archive", qos: .utility)
    // 以下状态只在 `queue` 上访问。
    private var file: AVAudioFile?
    private var failed = false

    /// 写入失败时调用一次（在编码队列上）。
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
                onError?("保存会议音频失败：\(error.localizedDescription)")
            }
        }
    }

    /// 写完排队的音频并关闭文件；`completion` 在编码队列上调用。
    func close(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            file?.close()
            file = nil
            completion?()
        }
    }

    /// 关闭并等待完成（测试和自测用）。
    func finish() async {
        await withCheckedContinuation { continuation in
            close { continuation.resume() }
        }
    }
}
