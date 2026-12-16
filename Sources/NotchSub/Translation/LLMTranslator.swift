import Foundation
import os

/// 用 LLM 翻译已确认的句子。
///
/// - 上下文：每句附带最近几句原文和译文，改善代词、术语的一致性（这是相对 Apple 翻译的主要优势）。
/// - 顺序：按提交顺序开始，最多 `maxConcurrency` 个同时在途；前一句的译文好了才会进入后一句的上下文。
/// - 流式：边生成边回调，刘海里的译文逐步更新。
/// - 超时：整句超过 `timeout` 就失败，由调用方回退到 Apple 翻译。
/// - 缓存：同一句原文、同样的上下文直接复用结果。
///
/// `submit` 应在同一线程按句子顺序调用（`AppController` 在主线程调用）；回调在任意线程。
final class LLMTranslator: @unchecked Sendable {
    struct Settings: Sendable {
        /// 引擎 id，写进 `translations.engine`，例如 `llm:<profile id>`。
        var engineID: String
        var model: String
        /// 目标语言代码（写进数据库）和英文名（写进提示词）。
        var targetCode: String
        var targetName: String
        /// 说话语言的英文名；自动识别时为 `nil`。
        var sourceName: String?
        var maxConcurrency = 2
        var timeout: Duration = .seconds(10)
        var contextSize = 4
        var temperature: Double? = 0.3
        /// 启用的术语。每次请求只放进在当前句或上下文里出现过的那些。
        var glossary: [GlossaryEntry] = []
    }

    struct GlossaryEntry: Sendable, Equatable {
        var source: String
        var target: String
    }

    struct Success: Sendable, Equatable {
        var text: String
        var engineID: String
        var model: String
        var targetLanguage: String
        var latencyMs: Int
        var fromCache: Bool
    }

    let settings: Settings
    private let provider: any LLMProvider
    private let lock = NSLock()
    private var queue: [Job] = []
    private var running = 0
    private var history: [Entry] = []
    private var cache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let logger = Logger(subsystem: "com.notchsub.app", category: "llm-translation")

    private static let cacheLimit = 300

    /// 已提交句子的原文和（完成后的）译文，作为后续句子的上下文。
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

    init(provider: any LLMProvider, settings: Settings) {
        self.provider = provider
        self.settings = settings
    }

    func submit(
        _ text: String,
        onPartial: @escaping @Sendable (String) -> Void,
        completion: @escaping @Sendable (Result<Success, Error>) -> Void
    ) {
        let entry = Entry(original: text)
        lock.withLock {
            let context = Array(history.suffix(settings.contextSize))
            history.append(entry)
            if history.count > 32 { history.removeFirst(history.count - 32) }
            queue.append(Job(entry: entry, context: context, onPartial: onPartial, completion: completion))
        }
        startNext()
    }

    private func startNext() {
        let next: Job? = lock.withLock {
            guard running < max(1, settings.maxConcurrency), !queue.isEmpty else { return nil }
            running += 1
            return queue.removeFirst()
        }
        guard let next else { return }
        Task.detached(priority: .userInitiated) { [self] in
            let result = await run(next)
            lock.withLock { running -= 1 }
            if case let .success(success) = result { next.entry.translation = success.text }
            next.completion(result)
            startNext()
        }
        // 并发上限大于 1 时，一次可以启动多个。
        startNext()
    }

    private func run(_ job: Job) async -> Result<Success, Error> {
        let context = job.context.map { ($0.original, $0.translation) }
        let key = Self.cacheKey(text: job.entry.original, context: context, settings: settings)
        if let cached = lock.withLock({ cache[key] }) {
            return .success(Success(text: cached, engineID: settings.engineID, model: settings.model,
                                    targetLanguage: settings.targetCode, latencyMs: 0, fromCache: true))
        }
        let request = Self.makeRequest(text: job.entry.original, context: context, settings: settings)
        let started = ContinuousClock.now
        let provider = provider
        let timeout = settings.timeout
        let onPartial = job.onPartial
        do {
            let raw = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    var text = ""
                    for try await event in provider.stream(request) {
                        switch event {
                        case let .delta(piece):
                            text += piece
                            let visible = Self.clean(text, final: false)
                            if !visible.isEmpty { onPartial(visible) }
                        case let .finished(stopReason, _):
                            if stopReason == "refusal" { throw LLMError.refused(nil) }
                        }
                    }
                    return text
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw LLMError.timedOut
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            let text = Self.clean(raw, final: true)
            guard !text.isEmpty else { throw LLMError.invalidResponse("译文为空") }
            lock.withLock {
                cache[key] = text
                cacheOrder.append(key)
                if cacheOrder.count > Self.cacheLimit { cache[cacheOrder.removeFirst()] = nil }
            }
            let elapsed = started.duration(to: .now)
            let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            return .success(Success(text: text, engineID: settings.engineID, model: settings.model,
                                    targetLanguage: settings.targetCode, latencyMs: ms, fromCache: false))
        } catch {
            logger.error("LLM 翻译失败：\(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    // MARK: - 提示词（纯函数，便于测试）

    static func systemPrompt(settings: Settings, glossary: [GlossaryEntry]? = nil) -> String {
        let glossary = glossary ?? settings.glossary
        var lines = [
            "You are a simultaneous interpreter for a live meeting. Translate the speaker's current sentence into \(settings.targetName).",
            "- The text comes from automatic speech recognition and may contain recognition errors or be cut mid-sentence; translate the intended meaning and do not complete unfinished thoughts.",
            "- Keep names, numbers, product names and technical terms accurate.",
            "- Use natural, concise spoken \(settings.targetName).",
            "- Output only the translation of the current sentence: no quotes, notes, explanations, or the original text.",
        ]
        if let source = settings.sourceName { lines.insert("The speaker is speaking \(source).", at: 1) }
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

    /// 在当前句或上下文原文里出现（不区分大小写）的术语。
    static func relevantGlossary(_ glossary: [GlossaryEntry], text: String, context: [(String, String?)]) -> [GlossaryEntry] {
        guard !glossary.isEmpty else { return [] }
        let haystack = ([text] + context.map(\.0)).joined(separator: "\n")
        return glossary.filter { !$0.source.isEmpty && haystack.range(of: $0.source, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    static func makeRequest(text: String, context: [(String, String?)], settings: Settings) -> LLMRequest {
        LLMRequest(
            system: systemPrompt(settings: settings, glossary: relevantGlossary(settings.glossary, text: text, context: context)),
            messages: [LLMMessage(role: .user, content: userMessage(text: text, context: context))],
            // 推理模型（以及总是先思考的 Claude）需要额外的输出空间。
            maxOutputTokens: 1024,
            temperature: settings.temperature
        )
    }

    /// 去掉推理模型的 `<think>…</think>`、首尾空白和包裹整句的引号。
    /// 流式过程中（`final == false`）思考还没结束时返回空串，避免把思考内容显示出来。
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
            // 只去掉包裹整句的那一对，句中还有同样的引号时保留。
            if !inner.contains(open) && !inner.contains(close) {
                text = String(inner).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            break
        }
        return text
    }

    static func cacheKey(text: String, context: [(String, String?)], settings: Settings) -> String {
        ([settings.engineID, settings.model, settings.targetCode, text] + context.map { $0.0 + "\u{1}" + ($0.1 ?? "") })
            .joined(separator: "\u{2}")
    }

    /// 语言代码的英文名，用在提示词里（`zh-Hans` → "Chinese (Simplified)"）。
    static func englishName(for code: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }
}
