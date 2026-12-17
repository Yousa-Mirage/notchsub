import Foundation
import Testing
@testable import NotchSub

/// A fake provider: decides its output from the last line of the user message, and records the requests it receives.
private final class FakeProvider: LLMProvider, @unchecked Sendable {
    var delay: Duration = .zero
    var stopReason: String? = "end_turn"
    var failWith: Error?
    var reply: @Sendable (String) -> [String] = { ["<", $0, ">"] }
    private let lock = NSLock()
    private var _requests: [LLMRequest] = []
    var requests: [LLMRequest] { lock.withLock { _requests } }

    func listModels() async throws -> [LLMModelInfo] { [] }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        lock.withLock { _requests.append(request) }
        let sentence = request.messages.last!.content.components(separatedBy: "\n").last!
        let (delay, stopReason, failWith, pieces) = (delay, stopReason, failWith, reply(sentence))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await Task.sleep(for: delay)
                    if let failWith { throw failWith }
                    for piece in pieces { continuation.yield(.delta(piece)) }
                    continuation.yield(.finished(stopReason: stopReason, usage: nil))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private func configuration(concurrency: Int = 1, timeout: Duration = .seconds(5)) -> LLMTranslator.Configuration {
    LLMTranslator.Configuration(
        engineID: "llm:test", model: "fake", targetCode: "zh-Hans", targetName: "Chinese (Simplified)",
        sourceName: "English", maxConcurrency: concurrency, timeout: timeout, contextSize: 2
    )
}

private func translate(_ translator: LLMTranslator, _ text: String) async -> (Result<LLMTranslator.Success, Error>, [String]) {
    let partials = PartialLog()
    let result = await withCheckedContinuation { continuation in
        translator.submit(text, onPartial: { partials.append($0) }, completion: { continuation.resume(returning: $0) })
    }
    return (result, partials.values)
}

private final class ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, Result<LLMTranslator.Success, Error>)] = []
    func append(_ text: String, _ result: Result<LLMTranslator.Success, Error>) { lock.withLock { entries.append((text, result)) } }
    var count: Int { lock.withLock { entries.count } }
    var texts: [String] { lock.withLock { entries.map(\.0) } }
    var allAbandoned: Bool {
        lock.withLock {
            entries.allSatisfy { entry in
                if case let .failure(error) = entry.1 { return error is LLMTranslator.Abandoned }
                return false
            }
        }
    }
}

private final class PartialLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String] = []
    func append(_ value: String) { lock.withLock { _values.append(value) } }
    var values: [String] { lock.withLock { _values } }
}

@Suite struct LLMTranslatorTests {
    @Test func streamsPartialsAndReturnsCleanResult() async throws {
        let provider = FakeProvider()
        let translator = LLMTranslator(provider: provider, configuration: configuration())
        let (result, partials) = await translate(translator, "Hello there.")
        let success = try result.get()
        #expect(success.text == "<Hello there.>")
        #expect(success.engineID == "llm:test")
        #expect(success.targetLanguage == "zh-Hans")
        #expect(!success.fromCache)
        #expect(partials == ["<", "<Hello there.", "<Hello there.>"])
        let request = try #require(provider.requests.first)
        #expect(request.system.contains("into Chinese (Simplified)"))
        #expect(request.system.contains("The speaker is speaking English."))
        #expect(request.messages.map(\.content) == ["Hello there."])
    }

    @Test func laterSentencesSeePreviousTranslationsAsContext() async throws {
        let provider = FakeProvider()
        let translator = LLMTranslator(provider: provider, configuration: configuration())
        _ = await translate(translator, "One.")
        _ = await translate(translator, "Two.")
        _ = await translate(translator, "Three.")
        _ = await translate(translator, "Four.")
        let last = try #require(provider.requests.last?.messages.first?.content)
        // contextSize = 2: only the two most recent sentences are included.
        #expect(last == """
            Earlier in the meeting (context only, do not translate again):
            - Two.
              → <Two.>
            - Three.
              → <Three.>

            Translate this sentence:
            Four.
            """)
    }

    @Test func submissionOrderIsPreservedWithSerialConcurrency() async throws {
        let provider = FakeProvider()
        provider.delay = .milliseconds(20)
        let translator = LLMTranslator(provider: provider, configuration: configuration(concurrency: 1))
        let log = PartialLog()
        await withTaskGroup(of: Void.self) { group in
            for text in ["a", "b", "c", "d"] {
                await withCheckedContinuation { submitted in
                    translator.submit(text, onPartial: { _ in }, completion: { result in
                        if case let .success(success) = result { log.append(success.text) }
                    })
                    submitted.resume()
                }
            }
            group.addTask { try? await Task.sleep(for: .milliseconds(400)) }
        }
        #expect(log.values == ["<a>", "<b>", "<c>", "<d>"])
        // When run serially, each sentence can see the previous sentence's translation.
        let contexts = provider.requests.map { $0.messages[0].content }
        #expect(contexts[3].contains("→ <c>"))
    }

    @Test func cachedWhenSameSentenceAndContext() async throws {
        let provider = FakeProvider()
        let translator = LLMTranslator(provider: provider, configuration: LLMTranslator.Configuration(
            engineID: "llm:test", model: "fake", targetCode: "zh-Hans", targetName: "Chinese", sourceName: nil, contextSize: 0
        ))
        _ = await translate(translator, "Yes.")
        let (second, _) = await translate(translator, "Yes.")
        #expect(try second.get().fromCache)
        #expect(provider.requests.count == 1)
    }

    @Test func timeoutFails() async {
        let provider = FakeProvider()
        provider.delay = .seconds(5)
        let translator = LLMTranslator(provider: provider, configuration: configuration(timeout: .milliseconds(50)))
        let (result, _) = await translate(translator, "Slow.")
        #expect(throws: LLMError.timedOut) { try result.get() }
    }

    @Test func refusalAndErrorsFail() async {
        let refusing = FakeProvider()
        refusing.stopReason = "refusal"
        let (refused, _) = await translate(LLMTranslator(provider: refusing, configuration: configuration()), "x")
        #expect(throws: LLMError.refused(nil)) { try refused.get() }

        let failing = FakeProvider()
        failing.failWith = LLMError.http(status: 500, message: "boom")
        let (failed, _) = await translate(LLMTranslator(provider: failing, configuration: configuration()), "x")
        #expect(throws: LLMError.http(status: 500, message: "boom")) { try failed.get() }

        let empty = FakeProvider()
        empty.reply = { _ in ["  "] }
        let (blank, _) = await translate(LLMTranslator(provider: empty, configuration: configuration()), "x")
        #expect(throws: LLMError.self) { try blank.get() }
    }

    @Test func abandonAllFailsQueuedAndRunningRequestsAtOnce() async throws {
        let provider = FakeProvider()
        provider.delay = .seconds(30)
        let translator = LLMTranslator(provider: provider, configuration: configuration(concurrency: 1, timeout: .seconds(60)))
        let results = ResultLog()
        for text in ["One.", "Two.", "Three."] {
            translator.submit(text, onPartial: { _ in }, completion: { results.append(text, $0) })
        }
        // Let the first request start, so one is running and two are queued.
        try await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        translator.abandonAll()
        while results.count < 3, started.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(Set(results.texts) == ["One.", "Two.", "Three."])
        #expect(results.allAbandoned)
        #expect(provider.requests.count == 1)

        // Later submissions are processed normally.
        provider.delay = .zero
        let (result, _) = await translate(translator, "One.")
        #expect(try result.get().text == "<One.>")
    }

    @Test func thinkingIsHiddenWhileStreaming() async throws {
        let provider = FakeProvider()
        provider.reply = { _ in ["<think>", "plan…", "</think>", "\n你好"] }
        let (result, partials) = await translate(LLMTranslator(provider: provider, configuration: configuration()), "Hi.")
        #expect(try result.get().text == "你好")
        #expect(!partials.contains { $0.contains("plan") })
        #expect(partials.last == "你好")
    }

    @Test(arguments: [
        ("  你好。 ", "你好。"),
        ("\"你好。\"", "你好。"),
        ("“你好。”", "你好。"),
        ("「你好」", "你好"),
        ("他说“好”然后走了", "他说“好”然后走了"),
        ("\"a\" and \"b\"", "\"a\" and \"b\""),
        ("<think>x</think>好", "好"),
        ("<think>unfinished", ""),
    ])
    func cleaning(raw: String, expected: String) {
        #expect(LLMTranslator.clean(raw, final: true) == expected)
    }

    @Test func glossaryGoesIntoSystemPrompt() {
        var s = configuration()
        s.glossary = [.init(source: "billing service", target: "计费服务")]
        s.sourceName = nil
        let prompt = LLMTranslator.systemPrompt(configuration: s)
        #expect(prompt.contains("billing service → 计费服务"))
        #expect(!prompt.contains("The speaker is speaking"))
    }

    @Test func englishLanguageNames() {
        #expect(LLMTranslator.englishName(for: "zh-Hans") == "Chinese, Simplified" || LLMTranslator.englishName(for: "zh-Hans").contains("Chinese"))
        #expect(LLMTranslator.englishName(for: "ja") == "Japanese")
    }
}
