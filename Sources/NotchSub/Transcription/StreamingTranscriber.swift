import Foundation
import WhisperKit

/// Sürekli gelen sesi kayan bir pencereyle Whisper'a verir ve sonuçları
/// "geçici" (hâlâ değişebilir) ve "kesin" (onaylanmış) olarak ayırır.
///
/// Strateji:
/// - Son onaylanan noktadan itibaren biriken ses her turda baştan yazıya dökülür.
/// - Birden fazla segment varsa sonuncusu hariç hepsi onaylanır ve sesi tampondan atılır.
/// - Sonda ≥0.6 sn sessizlik varsa ya da pencere 20 sn'yi aştıysa hepsi onaylanır.
/// 已确认的一句话。`start`/`end` 是绝对时间（秒），从这个 `SampleBuffer` 创建起算。
struct TranscriptSegment: Sendable, Equatable {
    var text: String
    var language: String?
    var start: TimeInterval
    var end: TimeInterval
    /// 被标记的片段（疑似幻觉、低置信度等）不在字幕里显示，但照常保存。
    var flags: SegmentFlags = []
}

final class StreamingTranscriber: @unchecked Sendable {
    struct Events {
        /// 临时结果；`nil` 表示清空。
        var partial: @Sendable (_ segment: TranscriptSegment?) -> Void
        var confirmed: @Sendable (_ segment: TranscriptSegment) -> Void
        var error: @Sendable (_ message: String) -> Void
    }

    private let engine: WhisperEngine
    private let buffer: SampleBuffer
    private let sampleRate = SystemAudioCapture.targetSampleRate

    private let minAudioSeconds = 0.6
    private let minNewAudioSeconds = 0.35
    private let finalizeSilenceSeconds = 0.6
    private let maxWindowSeconds = 20.0

    init(engine: WhisperEngine, buffer: SampleBuffer) {
        self.engine = engine
        self.buffer = buffer
    }

    func run(language: String?, events: Events) async {
        var lastTotal = 0
        var pending: TranscriptSegment?

        func flushPartial() {
            if let segment = pending {
                events.confirmed(segment)
                pending = nil
                events.partial(nil)
            }
        }

        while !Task.isCancelled {
            let (audio, total) = buffer.snapshot()
            let newSeconds = Double(total - lastTotal) / sampleRate
            let duration = Double(audio.count) / sampleRate

            guard duration >= minAudioSeconds, newSeconds >= minNewAudioSeconds else {
                try? await Task.sleep(for: .milliseconds(80))
                continue
            }
            lastTotal = total
            // 窗口第一个样本的绝对时间：Whisper 给出的片段时间都相对于窗口开头。
            let windowStart = Double(total - audio.count) / sampleRate
            func absolute(_ segment: CleanSegment, _ language: String?) -> TranscriptSegment {
                TranscriptSegment(
                    text: segment.text,
                    language: language,
                    start: windowStart + Double(segment.start),
                    end: windowStart + Double(segment.end),
                    flags: segment.flags
                )
            }

            // Konuşma yoksa bekleyen metni kesinleştir, sessiz sesi at.
            guard EnergyVAD.hasVoice(audio) else {
                flushPartial()
                buffer.dropFirst(audio.count - Int(0.3 * sampleRate))
                continue
            }

            let output: WhisperEngine.Output
            do {
                output = try await engine.transcribe(audio, language: language)
            } catch {
                if Task.isCancelled { break }
                events.error(error.localizedDescription)
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            if Task.isCancelled { break }

            let segments = output.segments.compactMap(Self.clean)
            let detected = output.language ?? language

            if segments.isEmpty {
                if duration > 8 {
                    flushPartial()
                    buffer.dropFirst(audio.count - Int(0.3 * sampleRate))
                }
                continue
            }

            let silence = EnergyVAD.trailingSilence(audio)
            if silence >= finalizeSilenceSeconds || duration >= maxWindowSeconds {
                // Cümle bitti: hepsini onayla.
                for segment in segments { events.confirmed(absolute(segment, detected)) }
                pending = nil
                events.partial(nil)
                let lastEnd = Double(segments.last!.end)
                let endSample = silence >= finalizeSilenceSeconds
                    ? audio.count - Int(0.2 * sampleRate)
                    : EnergyVAD.quietestPoint(in: audio, from: lastEnd - 0.4, to: lastEnd + 0.2)
                buffer.dropFirst(min(endSample, audio.count))
            } else if segments.count >= 2 {
                // Son segment hariç hepsini onayla.
                let stable = segments.dropLast()
                for segment in stable { events.confirmed(absolute(segment, detected)) }
                // Zaman damgaları kelime sınırına tam oturmaz; sınır civarındaki en sessiz noktadan kes.
                let cut = EnergyVAD.quietestPoint(
                    in: audio,
                    from: Double(min(stable.last!.end, segments.last!.start)) - 0.4,
                    to: Double(max(stable.last!.end, segments.last!.start)) + 0.2
                )
                buffer.dropFirst(min(cut, audio.count))
                let last = absolute(segments.last!, detected)
                pending = last
                events.partial(last)
            } else {
                let only = absolute(segments[0], detected)
                pending = only
                events.partial(only)
            }
        }
    }

    // MARK: - Temizlik ve halüsinasyon filtresi

    struct CleanSegment: Equatable {
        var text: String
        var start: Float
        var end: Float
        var flags: SegmentFlags = []
    }

    private static let specialTokens = try! NSRegularExpression(pattern: "<\\|[^|]*\\|>")

    /// Whisper'ın sessizlik/müzikte sık uydurduğu kalıplar.
    private static let hallucinations: Set<String> = [
        "thank you", "thanks for watching", "thank you for watching", "thank you very much",
        "please subscribe", "subtitles by the amaraorg community", "you", "bye",
        "altyazı mk", "izlediğiniz için teşekkürler", "teşekkürler",
    ]

    /// 清理 Whisper 的输出片段。
    /// 只丢弃没有内容的片段（空白、特殊 token、[Music] 这类注释、纯标点）；
    /// 可疑但可能是真话的片段（"Thank you"、低置信度、重复）打上标记保留，由调用方决定是否显示。
    static func clean(_ segment: TranscriptionSegment) -> CleanSegment? {
        var text = segment.text
        text = specialTokens.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
        )
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // [Music], (applause), ♪ ... gibi açıklamalar
        if let first = text.first, let last = text.last,
           "[(*♪".contains(first), "])*♪".contains(last) { return nil }
        if text.allSatisfy({ $0.isPunctuation || $0.isWhitespace || $0 == "♪" }) { return nil }

        var flags: SegmentFlags = []
        if segment.noSpeechProb > 0.6, segment.avgLogprob < -0.7 { flags.insert(.lowConfidence) }
        if segment.compressionRatio > 2.6 { flags.insert(.repetitive) }

        let normalized = text.lowercased()
            .filter { $0.isLetter || $0.isWhitespace }
            .trimmingCharacters(in: .whitespaces)
        if hallucinations.contains(normalized) { flags.insert(.possibleHallucination) }

        return CleanSegment(text: text, start: segment.start, end: segment.end, flags: flags)
    }
}
