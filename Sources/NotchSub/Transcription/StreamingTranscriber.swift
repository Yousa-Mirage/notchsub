import Foundation
import WhisperKit

/// A confirmed sentence. `start`/`end` are absolute times (seconds) counted from the creation of this `SampleBuffer`.
struct TranscriptSegment: Sendable, Equatable {
    var text: String
    var language: String?
    var start: TimeInterval
    var end: TimeInterval
    /// Flagged segments (suspected hallucination, low confidence, etc.) are not shown in the subtitles but are saved as usual.
    var flags: SegmentFlags = []
}

/// Feeds continuously arriving audio to Whisper through a sliding window and splits the results
/// into "partial" (may still change) and "final" (confirmed).
///
/// Strategy:
/// - Audio accumulated since the last confirmed point is transcribed from the start on every round.
/// - If there are multiple segments, all but the last are confirmed and their audio is dropped from the buffer.
/// - If there is ≥0.6 s of trailing silence, or the window exceeds 20 s, everything is confirmed.
final class StreamingTranscriber: @unchecked Sendable {
    struct Events {
        /// Partial result; `nil` means clear.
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
            // Absolute time of the window's first sample: segment times from Whisper are relative to the window start.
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

            // If there is no speech, confirm any pending text and drop the silent audio.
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
                // Sentence ended: confirm everything.
                for segment in segments { events.confirmed(absolute(segment, detected)) }
                pending = nil
                events.partial(nil)
                let lastEnd = Double(segments.last!.end)
                let endSample = silence >= finalizeSilenceSeconds
                    ? audio.count - Int(0.2 * sampleRate)
                    : EnergyVAD.quietestPoint(in: audio, from: lastEnd - 0.4, to: lastEnd + 0.2)
                buffer.dropFirst(min(endSample, audio.count))
            } else if segments.count >= 2 {
                // Confirm everything except the last segment.
                let stable = segments.dropLast()
                for segment in stable { events.confirmed(absolute(segment, detected)) }
                // Timestamps do not land exactly on word boundaries; cut at the quietest point near the boundary.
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

    // MARK: - Cleanup and hallucination filter

    struct CleanSegment: Equatable {
        var text: String
        var start: Float
        var end: Float
        var flags: SegmentFlags = []
    }

    private static let specialTokens = try! NSRegularExpression(pattern: "<\\|[^|]*\\|>")

    /// Patterns Whisper often makes up during silence/music.
    private static let hallucinations: Set<String> = [
        "thank you", "thanks for watching", "thank you for watching", "thank you very much",
        "please subscribe", "subtitles by the amaraorg community", "you", "bye",
        "altyazı mk", "izlediğiniz için teşekkürler", "teşekkürler",
    ]

    /// Cleans up Whisper's output segments.
    /// Only segments with no content are discarded (blank, special tokens, annotations like [Music], pure punctuation);
    /// suspicious but possibly genuine segments ("Thank you", low confidence, repetition) are flagged and kept, and the caller decides whether to show them.
    static func clean(_ segment: TranscriptionSegment) -> CleanSegment? {
        var text = segment.text
        text = specialTokens.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
        )
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Annotations such as [Music], (applause), ♪ ...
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
