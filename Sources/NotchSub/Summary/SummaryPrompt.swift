import Foundation

/// Prompts and tuning constants for post-meeting summaries, all in one place.
///
/// Structured output is asked for in the prompt and parsed leniently (`SummaryParser`), with one retry on bad JSON,
/// instead of a provider-specific "JSON mode": OpenAI-compatible servers differ in what `response_format` they accept
/// (Ollama, LM Studio, llama.cpp, DeepSeek, OpenRouter…), Anthropic and Apple's on-device model each have their own
/// mechanism, and every model tried follows a plain "return only this JSON" instruction well enough.
enum SummaryPrompt {
    /// Bump when the prompts or the JSON shape change; stored with each summary.
    static let version = 1

    /// Automatic summaries skip meetings with fewer usable (unflagged) sentences than this.
    static let minimumSentencesForAutoRun = 8
    /// After a meeting ends, how long the automatic summary waits for its LLM translations to finish.
    static let translationWait: Duration = .seconds(60)
    /// At most this many key points per part, to keep long meetings readable.
    static let maxKeyPointsPerChunk = 8

    /// How big a part of the transcript one request handles, and how much the model may write back.
    struct Budget: Equatable, Sendable {
        /// Transcript tokens per part (estimated with `SummaryTranscript.estimatedTokens`).
        var chunkTokens: Int
        /// A part never spans more than this much meeting time.
        var chunkDuration: Duration
        var maxOutputTokens: Int
        /// Upper bound for one request, on top of the provider's own idle timeout.
        var requestTimeout: Duration
        /// Input budget for the request that merges the parts' overviews.
        var mergeTokens: Int
    }

    /// - Apple's on-device model has a context of about 4k tokens shared by prompt and answer, so parts are small.
    /// - Local servers often run with a 4k–8k context by default (Ollama, LM Studio) and may be reasoning models
    ///   that think before answering, so parts stay around 10 minutes with generous output and time.
    /// - Remote models have large contexts; bigger parts mean fewer requests and better coherence.
    static func budget(for profile: LLMProfile) -> Budget {
        if profile.kind == .appleOnDevice {
            return Budget(chunkTokens: 1500, chunkDuration: .seconds(4 * 60), maxOutputTokens: 1200,
                          requestTimeout: .seconds(180), mergeTokens: 1800)
        }
        if profile.isLocal {
            return Budget(chunkTokens: 3000, chunkDuration: .seconds(10 * 60), maxOutputTokens: 4096,
                          requestTimeout: .seconds(600), mergeTokens: 3000)
        }
        return Budget(chunkTokens: 12000, chunkDuration: .seconds(20 * 60), maxOutputTokens: 4096,
                      requestTimeout: .seconds(300), mergeTokens: 12000)
    }

    // MARK: - Per-part extraction

    static func chunkSystem(language: String, part: Int, of parts: Int, range: String, hasSpeakers: Bool) -> String {
        var lines = [
            "You take notes for a meeting from its automatic speech recognition transcript.",
            "The transcript may contain recognition errors: infer the intended meaning, and never invent facts that are not in it.",
        ]
        if hasSpeakers {
            lines.append("Each line is \"[id] time Speaker: text\"; the number in brackets is the line id.")
            lines.append("\"Me\" is the person taking these notes (their microphone); \"Others\" is everyone else in the meeting (possibly several people).")
        } else {
            lines.append("Each line is \"[id] time text\"; the number in brackets is the line id.")
        }
        if parts > 1 {
            lines.append("This is part \(part) of \(parts) of the meeting (\(range)); summarize only this part.")
        }
        lines += [
            "",
            "Return only a JSON object, without Markdown code fences or any other text, in exactly this shape:",
            #"{"overview": "2-4 sentences", "key_points": [{"text": "...", "lines": [12, 13]}], "decisions": [{"text": "...", "lines": [20]}], "action_items": [{"text": "...", "owner": "who or null", "due": "when or null", "lines": [31]}]}"#,
            "",
            "Rules:",
            "- Write every text value in \(language). Keep names, numbers, product names and technical terms accurate.",
            "- \"lines\" lists the ids of the lines each item is based on. Cite only ids that appear in the transcript.",
            "- key_points: the main topics and facts, at most \(maxKeyPointsPerChunk).",
            "- decisions: only things that were explicitly agreed or decided.",
            "- action_items: concrete tasks someone committed to or was asked to do. owner and due are null when not stated.",
            "- Use an empty array when there is nothing for a key.",
        ]
        return lines.joined(separator: "\n")
    }

    static func chunkUser(transcript: String) -> String {
        "Transcript:\n\(transcript)"
    }

    /// Added to the system prompt when the first answer could not be parsed.
    static let retryReminder = "Your previous answer was not valid JSON. Answer again with only the JSON object: start with { and end with }, no code fences, no comments."

    // MARK: - Merging the parts

    static func mergeSystem(language: String) -> String {
        [
            "You combine the summaries of consecutive parts of one meeting into a single overview.",
            "Write in \(language): one paragraph of 3-6 sentences covering the purpose of the meeting, the main topics and the outcome.",
            "Use only what the part summaries say. Return only the overview text, without a heading, list or quotes.",
        ].joined(separator: "\n")
    }

    static func mergeUser(parts: [(range: String, overview: String)]) -> String {
        parts.enumerated().map { "Part \($0.offset + 1) (\($0.element.range)):\n\($0.element.overview)" }
            .joined(separator: "\n\n")
    }
}
