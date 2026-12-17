import Foundation
import os

/// Translates confirmed sentences with an LLM.
///
/// - Context: each sentence carries the last few source sentences and translations, improving consistency of pronouns and terminology (the main advantage over Apple translation).
/// - Order: requests start in submission order, with at most `maxConcurrency` in flight; a sentence's translation must finish before it enters the context of the next one.
/// - Streaming: callbacks fire as text is generated, so the translation in the notch updates progressively.
/// - Timeout: a sentence fails if it exceeds `timeout`; the caller then falls back to Apple translation.
/// - Cache: the same source sentence with the same context reuses the previous result.
/// - Abandoning: `abandonAll()` fails queued requests at once and cancels running ones with `Abandoned`, so when the service
///   is known to be down the caller can fall back right away instead of waiting for each timeout.
///
/// `submit` must be called on a single thread in sentence order (`AppController` calls it on the main thread); callbacks arrive on arbitrary threads.
final class LLMTranslator: @unchecked Sendable {
    struct Configuration: Sendable {
        /// Engine id, written to `translations.engine`, e.g. `llm:<profile id>`.
        var engineID: String
        var model: String
        /// Target language code (written to the database) and English name (written into the prompt).
        var targetCode: String
        var targetName: String
        /// English name of the spoken language; `nil` when auto-detected.
        var sourceName: String?
        var maxConcurrency = 2
        var timeout: Duration = .seconds(10)
        var contextSize = 4
        var temperature: Double? = 0.3
        /// Enabled glossary terms. Each request includes only those that appear in the current sentence or its context.
        var glossary: [GlossaryEntry] = []
    }

    struct GlossaryEntry: Sendable, Equatable {
        var source: String
        var target: String
    }

    /// The request was dropped by `abandonAll()` before it finished.
    struct Abandoned: Error, Equatable {}

    struct Success: Sendable, Equatable {
        var text: String
        var engineID: String
        var model: String
        var targetLanguage: String
        var latencyMs: Int
        var fromCache: Bool
    }

    let configuration: Configuration
    private let provider: any LLMProvider
    private let lock = NSLock()
    private var queue: [Job] = []
    /// Requests in flight, keyed by an id private to `startNext()`.
    private var running: [UUID: Task<Void, Never>] = [:]
    private var history: [Entry] = []
    private var cache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let logger = Logger(category: "llm-translation")

    private static let cacheLimit = 300

    /// Source text and (once finished) translation of submitted sentences, used as context for later sentences.
    /// `translation` is read and written only under `lock`.
    private final class Entry: @unchecked Sendable {
        let original: String
        var translation: String?
        init(original: String) { self.original = original }
    }

    private struct Job {
        let entry: Entry
        let context: [Entry]
        let onPartial: @Sendable (String) -> Void
        let completion: @Sendable (Result<Success, Error>) -> Void
    }

    init(provider: any LLMProvider, configuration: Configuration) {
        self.provider = provider
        self.configuration = configuration
    }

    func submit(
        _ text: String,
        onPartial: @escaping @Sendable (String) -> Void,
        completion: @escaping @Sendable (Result<Success, Error>) -> Void
    ) {
        let entry = Entry(original: text)
        lock.withLock {
            let context = Array(history.suffix(configuration.contextSize))
            history.append(entry)
            if history.count > 32 { history.removeFirst(history.count - 32) }
            queue.append(Job(entry: entry, context: context, onPartial: onPartial, completion: completion))
        }
        startNext()
    }

    private func startNext() {
        let started: Bool = lock.withLock {
            guard running.count < max(1, configuration.maxConcurrency), !queue.isEmpty else { return false }
            let job = queue.removeFirst()
            let id = UUID()
            // Created under the lock so `abandonAll()` always sees it; the body needs the lock too, so it can't finish first.
            running[id] = Task.detached(priority: .userInitiated) { [self] in
                let result = await run(job)
                lock.withLock {
                    _ = running.removeValue(forKey: id)
                    // Later jobs read this entry as context (under the lock), possibly while this one finishes.
                    if case let .success(success) = result { job.entry.translation = success.text }
                }
                job.completion(result)
                startNext()
            }
            return true
        }
        // With a concurrency limit above 1, several can be started at once.
        if started { startNext() }
    }

    /// Fails every queued request and cancels the running ones; all of them complete with `Abandoned`.
    /// Later submissions are processed normally.
    func abandonAll() {
        let (jobs, tasks) = lock.withLock {
            defer { queue.removeAll() }
            return (queue, Array(running.values))
        }
        for task in tasks { task.cancel() }
        for job in jobs { job.completion(.failure(Abandoned())) }
    }

    private func run(_ job: Job) async -> Result<Success, Error> {
        // A context entry's translation is written by its own job when it finishes, so read it under the lock.
        let context = lock.withLock { job.context.map { ($0.original, $0.translation) } }
        let key = Self.cacheKey(text: job.entry.original, context: context, configuration: configuration)
        if let cached = lock.withLock({ cache[key] }) {
            return .success(Success(text: cached, engineID: configuration.engineID, model: configuration.model,
                                    targetLanguage: configuration.targetCode, latencyMs: 0, fromCache: true))
        }
        let request = Self.makeRequest(text: job.entry.original, context: context, configuration: configuration)
        let started = ContinuousClock.now
        let provider = provider
        let timeout = configuration.timeout
        let onPartial = job.onPartial
        do {
            let raw = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await provider.collect(request) { text in
                        let visible = Self.clean(text, final: false)
                        if !visible.isEmpty { onPartial(visible) }
                    }
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw LLMError.timedOut
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            // A cancelled stream ends early without an error; its text is incomplete.
            if Task.isCancelled { throw Abandoned() }
            let text = Self.clean(raw, final: true)
            guard !text.isEmpty else { throw LLMError.invalidResponse(String(localized: "The translation is empty")) }
            lock.withLock {
                cache[key] = text
                cacheOrder.append(key)
                if cacheOrder.count > Self.cacheLimit { cache[cacheOrder.removeFirst()] = nil }
            }
            let ms = started.duration(to: .now).milliseconds
            return .success(Success(text: text, engineID: configuration.engineID, model: configuration.model,
                                    targetLanguage: configuration.targetCode, latencyMs: ms, fromCache: false))
        } catch {
            if Task.isCancelled { return .failure(Abandoned()) }
            logger.error("LLM translation failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    // MARK: - Prompt (pure functions, easy to test)

    static func systemPrompt(configuration: Configuration, glossary: [GlossaryEntry]? = nil) -> String {
        let glossary = glossary ?? configuration.glossary
        var lines = [
            "You are a simultaneous interpreter for a live meeting. Translate the speaker's current sentence into \(configuration.targetName).",
            "- The text comes from automatic speech recognition and may contain recognition errors or be cut mid-sentence; translate the intended meaning and do not complete unfinished thoughts.",
            "- Keep names, numbers, product names and technical terms accurate.",
            "- Use natural, concise spoken \(configuration.targetName).",
            "- Output only the translation of the current sentence: no quotes, notes, explanations, or the original text.",
        ]
        if let source = configuration.sourceName { lines.insert("The speaker is speaking \(source).", at: 1) }
        if !glossary.isEmpty {
            lines.append("- Use these fixed translations for terms:")
            lines += glossary.map { "  \($0.source) → \($0.target)" }
        }
        return lines.joined(separator: "\n")
    }

    static func userMessage(text: String, context: [(String, String?)]) -> String {
        guard !context.isEmpty else { return text }
        var message = "Earlier in the meeting (context only, do not translate again):\n"
        for (original, translation) in context {
            message += "- \(original)"
            if let translation { message += "\n  → \(translation)" }
            message += "\n"
        }
        message += "\nTranslate this sentence:\n\(text)"
        return message
    }

    /// Glossary terms that appear (case-insensitively) in the current sentence or the context source text.
    static func relevantGlossary(_ glossary: [GlossaryEntry], text: String, context: [(String, String?)]) -> [GlossaryEntry] {
        guard !glossary.isEmpty else { return [] }
        let haystack = ([text] + context.map(\.0)).joined(separator: "\n")
        return glossary.filter { !$0.source.isEmpty && haystack.range(of: $0.source, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    static func makeRequest(text: String, context: [(String, String?)], configuration: Configuration) -> LLMRequest {
        LLMRequest(
            system: systemPrompt(configuration: configuration, glossary: relevantGlossary(configuration.glossary, text: text, context: context)),
            messages: [LLMMessage(role: .user, content: userMessage(text: text, context: context))],
            // Reasoning models (and Claude, which always thinks first) need extra output space.
            maxOutputTokens: 1024,
            temperature: configuration.temperature
        )
    }

    /// Strips a reasoning model's `<think>…</think>`, leading/trailing whitespace, and quotes wrapping the whole sentence.
    /// While streaming (`final == false`), returns an empty string if thinking has not finished, so the thinking text is never shown.
    static func clean(_ raw: String, final: Bool) -> String {
        var text = raw
        while let open = text.range(of: "<think>") {
            if let close = text.range(of: "</think>", range: open.upperBound ..< text.endIndex) {
                text.removeSubrange(open.lowerBound ..< close.upperBound)
            } else {
                text.removeSubrange(open.lowerBound ..< text.endIndex)
                if !final { return "" }
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("「", "」"), ("『", "』"), ("'", "'")]
        for (open, close) in pairs where text.count >= 2 && text.first == open && text.last == close {
            let inner = text.dropFirst().dropLast()
            // Strip only the pair wrapping the whole sentence; keep identical quotes inside the sentence.
            if !inner.contains(open) && !inner.contains(close) {
                text = String(inner).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            break
        }
        return text
    }

    static func cacheKey(text: String, context: [(String, String?)], configuration: Configuration) -> String {
        ([configuration.engineID, configuration.model, configuration.targetCode, text] + context.map { $0.0 + "\u{1}" + ($0.1 ?? "") })
            .joined(separator: "\u{2}")
    }

    /// English name of a language code, used in the prompt (`zh-Hans` → "Chinese (Simplified)").
    static func englishName(for code: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }
}
