import Foundation
import Testing
@testable import NotchSub

/// A provider whose behavior can be switched between requests; counts the requests it receives.
private final class SwitchableProvider: LLMProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _failure: Error?
    private var _delay: Duration = .zero
    private var _requests = 0

    var failure: Error? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    var delay: Duration {
        get { lock.withLock { _delay } }
        set { lock.withLock { _delay = newValue } }
    }

    var requests: Int { lock.withLock { _requests } }

    func listModels() async throws -> [LLMModelInfo] { [] }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let (failure, delay) = lock.withLock {
            _requests += 1
            return (_failure, _delay)
        }
        let sentence = request.messages.last!.content.components(separatedBy: "\n").last!
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await Task.sleep(for: delay)
                    if let failure { throw failure }
                    continuation.yield(.delta("<\(sentence)>"))
                    continuation.yield(.finished(stopReason: "end_turn", usage: nil))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor
private final class TestClock {
    var now = ContinuousClock.now
    func advance(_ seconds: Int) { now += .seconds(seconds) }
}

@MainActor
private final class Harness {
    let provider = SwitchableProvider()
    let clock = TestClock()
    let router: LLMTranslationRouter
    var transitions: [LLMCircuitBreaker.Transition] = []

    init(usesInternet: Bool = true, concurrency: Int = 1, timeout: Duration = .seconds(5)) {
        let translator = LLMTranslator(provider: provider, configuration: LLMTranslator.Configuration(
            engineID: "llm:test", model: "fake", targetCode: "zh-Hans", targetName: "Chinese", sourceName: nil,
            maxConcurrency: concurrency, timeout: timeout, contextSize: 0
        ))
        let clock = clock
        router = LLMTranslationRouter(translator: translator, usesInternet: usesInternet) { clock.now }
        router.onTransition = { [weak self] in self?.transitions.append($0) }
    }

    func translate(_ text: String) async -> LLMTranslationRouter.Outcome {
        await withCheckedContinuation { continuation in
            router.translate(text, onPartial: { _ in }, completion: { continuation.resume(returning: $0) })
        }
    }

    /// `true` if the sentence was translated by the LLM.
    func viaLLM(_ text: String) async -> Bool {
        if case .translated = await translate(text) { return true }
        return false
    }
}

@MainActor
@Suite struct LLMTranslationRouterTests {
    @Test func offlinePausesThenProbeResumes() async {
        let harness = Harness()
        #expect(await harness.viaLLM("One."))

        harness.provider.failure = URLError(.notConnectedToInternet)
        #expect(await !harness.viaLLM("Two."))
        #expect(harness.transitions == [.paused(.offline, retryAfter: .seconds(15))])

        // While paused, sentences go straight to Apple Translation without touching the provider.
        let requests = harness.provider.requests
        for text in ["Three.", "Four.", "Five."] { #expect(await !harness.viaLLM(text)) }
        #expect(harness.provider.requests == requests)

        // After the cool-down, the next sentence probes; the service is back.
        harness.provider.failure = nil
        harness.clock.advance(15)
        #expect(await harness.viaLLM("Six."))
        #expect(harness.transitions.last == .resumed)
        #expect(await harness.viaLLM("Seven."))
    }

    @Test func failedProbeKeepsUsingAppleWithLongerCooldown() async {
        let harness = Harness()
        harness.provider.failure = URLError(.notConnectedToInternet)
        _ = await harness.viaLLM("One.")
        harness.clock.advance(15)
        #expect(await !harness.viaLLM("Probe."))
        #expect(harness.transitions.last == .paused(.offline, retryAfter: .seconds(30)))
        harness.clock.advance(29)
        let requests = harness.provider.requests
        #expect(await !harness.viaLLM("Still paused."))
        #expect(harness.provider.requests == requests)
    }

    @Test func timeoutsTripAndAbandonQueuedSentences() async throws {
        let harness = Harness(concurrency: 1, timeout: .milliseconds(100))
        harness.provider.delay = .seconds(30)
        var outcomes: [LLMTranslationRouter.Outcome] = []
        let started = ContinuousClock.now
        for text in ["One.", "Two.", "Three.", "Four.", "Five."] {
            harness.router.translate(text, onPartial: { _ in }, completion: { outcomes.append($0) })
        }
        while outcomes.count < 5, started.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Two timeouts trip the breaker; the three queued sentences fall back at once instead of timing out one by one.
        #expect(outcomes == Array(repeating: .fallback, count: 5))
        // The translator may start the third request before the trip reaches the main actor; it is cancelled right away.
        #expect(harness.provider.requests <= 3)
        #expect(started.duration(to: .now) < .milliseconds(1000))
        #expect(harness.transitions == [.paused(.timedOut, retryAfter: .seconds(15))])
    }

    @Test func networkLossAndReturn() async {
        let harness = Harness()
        harness.router.networkChanged(available: false)
        #expect(harness.transitions == [.paused(.offline, retryAfter: nil)])
        #expect(await !harness.viaLLM("One."))
        #expect(harness.provider.requests == 0)

        harness.router.networkChanged(available: true)
        #expect(await harness.viaLLM("Two."))
        #expect(harness.transitions.last == .resumed)
    }

    @Test func localServiceIgnoresInternetLoss() async {
        let harness = Harness(usesInternet: false)
        harness.router.networkChanged(available: false)
        #expect(harness.transitions.isEmpty)
        #expect(await harness.viaLLM("One."))
    }

    @Test func badKeySuspendsUntilReconfigured() async {
        let harness = Harness()
        harness.provider.failure = LLMError.http(status: 401, message: "Invalid API key")
        #expect(await !harness.viaLLM("One."))
        guard case let .suspended(message) = harness.transitions.last else {
            Issue.record("expected a suspension, got \(harness.transitions)")
            return
        }
        #expect(message.contains("Invalid API key"))
        harness.clock.advance(3600)
        harness.router.networkChanged(available: false)
        harness.router.networkChanged(available: true)
        #expect(await !harness.viaLLM("Two."))
        #expect(harness.provider.requests == 1)
    }

    @Test func refusalFallsBackWithoutPausing() async {
        let harness = Harness()
        harness.provider.failure = LLMError.refused(nil)
        for text in ["One.", "Two.", "Three.", "Four."] { #expect(await !harness.viaLLM(text)) }
        #expect(harness.transitions.isEmpty)
        #expect(harness.provider.requests == 4)
    }
}
