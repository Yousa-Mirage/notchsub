import Foundation

/// The transcript as the summarizer sees it: stored sentences without flagged ones (suspected hallucinations, low
/// confidence, repetition, microphone echo), numbered with short line ids the model cites instead of UUIDs.
///
/// Translations are left out: they would double the size, are made sentence by sentence with little context (some by
/// Apple Translation as a fallback), and the model reads the original and writes the summary in the target language itself.
struct SummaryTranscript: Sendable, Equatable {
    struct Line: Sendable, Equatable {
        /// 1-based id shown to the model, `[ref]`.
        var ref: Int
        var segmentId: UUID
        var startMs: Int
        var endMs: Int
        var channel: SegmentChannel
        var text: String
    }

    /// A consecutive part of the transcript sent in one request.
    struct Chunk: Sendable, Equatable {
        var lines: [Line]
        var startMs: Int { lines.first?.startMs ?? 0 }
        var endMs: Int { lines.map(\.endMs).max() ?? startMs }
    }

    var lines: [Line]
    /// The meeting has microphone ("me") sentences, so lines carry speaker labels.
    var hasSpeakers: Bool

    init(lines transcript: [TranscriptLine]) {
        let usable = transcript
            .map(\.segment)
            .filter { $0.flags.isEmpty && !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        lines = usable.enumerated().map { index, segment in
            Line(ref: index + 1, segmentId: segment.id, startMs: segment.startMs, endMs: segment.endMs,
                 channel: segment.channel, text: segment.original.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        hasSpeakers = usable.contains { $0.channel == .me }
    }

    var isEmpty: Bool { lines.isEmpty }

    /// Speaker labels are fixed English words: they are part of the (English) prompt, not of the UI.
    static func speaker(_ channel: SegmentChannel) -> String {
        channel == .me ? "Me" : "Others"
    }

    func render(_ lines: [Line]) -> String {
        lines.map(render).joined(separator: "\n")
    }

    func render(_ line: Line) -> String {
        let clock = TranscriptExporter.clock(line.startMs, withHours: false)
        let speaker = hasSpeakers ? " \(Self.speaker(line.channel)):" : ""
        return "[\(line.ref)] \(clock)\(speaker) \(line.text)"
    }

    /// Rough token count without a tokenizer: CJK, kana and Hangul characters count about one token each, other
    /// text about four characters per token. Errs on the high side, which is the safe side for context limits.
    static func estimatedTokens(_ text: String) -> Int {
        var wide = 0
        var narrow = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 { wide += 1 } else { narrow += 1 }
        }
        return wide + (narrow + 3) / 4
    }

    /// Splits the transcript into parts of at most `budget.chunkTokens` estimated tokens and `budget.chunkDuration`
    /// of meeting time. A single sentence larger than the budget gets a part of its own. A short tail is folded into
    /// the previous part when that stays close to the budget, so the last request isn't a few stray sentences.
    func chunks(budget: SummaryPrompt.Budget) -> [Chunk] {
        let maxMs = Int(budget.chunkDuration.components.seconds * 1000)
        var chunks: [Chunk] = []
        var current: [Line] = []
        var tokens = 0
        for line in lines {
            let cost = Self.estimatedTokens(render(line)) + 1
            if let first = current.first, tokens + cost > budget.chunkTokens || line.startMs - first.startMs >= maxMs {
                chunks.append(Chunk(lines: current))
                current = []
                tokens = 0
            }
            current.append(line)
            tokens += cost
        }
        if !current.isEmpty {
            if let previous = chunks.last {
                let previousTokens = Self.estimatedTokens(render(previous.lines))
                let tailIsSmall = tokens * 5 < budget.chunkTokens && (current.last!.endMs - current[0].startMs) * 5 < maxMs
                if tailIsSmall, previousTokens + tokens <= budget.chunkTokens * 6 / 5 {
                    chunks[chunks.count - 1].lines += current
                    return chunks
                }
            }
            chunks.append(Chunk(lines: current))
        }
        return chunks
    }
}
