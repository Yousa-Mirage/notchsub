import Foundation
import Testing
@testable import NotchSub

/// Intercepts requests with a fake URLProtocol: tests are told apart by host (they run in parallel), and the received requests are recorded.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body: String
        var headers: [String: String] = [:]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var requests: [String: [(URLRequest, Data?)]] = [:]

    /// Returns a host that belongs only to the caller, and a configured session.
    static func session(reply: Reply) -> (host: String, session: URLSession) {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        lock.withLock { replies[host] = reply }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return (host, URLSession(configuration: configuration))
    }

    static func recorded(_ host: String) -> [(URLRequest, Data?)] {
        lock.withLock { requests[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            body = data
        }
        let reply: Reply? = Self.lock.withLock {
            Self.requests[host, default: []].append((request, body))
            return Self.replies[host]
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers.merging(["Content-Type": "text/event-stream"]) { current, _ in current })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func json(_ data: Data?) throws -> [String: Any] {
    let data = try #require(data)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

private func collect(_ stream: AsyncThrowingStream<LLMEvent, Error>) async throws -> (text: String, finish: LLMEvent?) {
    var text = ""
    var finish: LLMEvent?
    for try await event in stream {
        if case let .delta(piece) = event { text += piece } else { finish = event }
    }
    return (text, finish)
}

private let request = LLMRequest(
    system: "Translate to Chinese.",
    messages: [LLMMessage(role: .user, content: "Hello")],
    maxOutputTokens: 200,
    temperature: 0.2
)

@Suite struct OpenAICompatibleProviderTests {
    @Test func streamsDeltasAndSendsStandardRequest() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: """
            data: {"choices":[{"delta":{"role":"assistant"}}]}

            data: {"choices":[{"delta":{"reasoning_content":"thinking…"}}]}

            data: {"choices":[{"delta":{"content":"你"}}]}

            data: {"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}

            data: [DONE]

            """))
        let provider = try OpenAICompatibleProvider(configuration: LLMConfiguration(
            kind: .openAICompatible, baseURL: URL(string: "http://\(host)/v1")!, model: "qwen3:8b",
            apiKey: "sk-test", headers: ["X-Title": "NotchSub"]
        ), session: session)
        let (text, finish) = try await collect(provider.stream(request))
        #expect(text == "你好")
        #expect(finish == .finished(stopReason: "stop", usage: nil))

        let (sent, body) = try #require(StubURLProtocol.recorded(host).first)
        #expect(sent.url?.path == "/v1/chat/completions")
        #expect(sent.httpMethod == "POST")
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(sent.value(forHTTPHeaderField: "X-Title") == "NotchSub")
        let payload = try json(body)
        #expect(payload["model"] as? String == "qwen3:8b")
        #expect(payload["stream"] as? Bool == true)
        #expect(payload["max_tokens"] as? Int == 200)
        #expect(payload["temperature"] as? Double == 0.2)
        let messages = try #require(payload["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "Translate to Chinese."], ["role": "user", "content": "Hello"]])
    }

    @Test func noAuthorizationHeaderWithoutKeyAndFinishesWithoutDone() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n"))
        let provider = try OpenAICompatibleProvider(configuration: LLMConfiguration(
            kind: .openAICompatible, baseURL: URL(string: "http://\(host)/v1/")!, model: "m"
        ), session: session)
        let (text, finish) = try await collect(provider.stream(request))
        #expect(text == "ok")
        #expect(finish == .finished(stopReason: nil, usage: nil))
        let sent = try #require(StubURLProtocol.recorded(host).first?.0)
        #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(sent.url?.path == "/v1/chat/completions")
    }

    @Test(arguments: [
        (#"{"error":{"message":"Invalid API key","type":"auth"}}"#, "Invalid API key"),
        (#"{"error":"model 'x' not found"}"#, "model 'x' not found"),
        ("Bad Gateway", "Bad Gateway"),
    ])
    func httpErrorsCarryServerMessage(body: String, message: String) async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(status: 401, body: body))
        let provider = try OpenAICompatibleProvider(configuration: LLMConfiguration(
            kind: .openAICompatible, baseURL: URL(string: "http://\(host)/v1")!, model: "m"
        ), session: session)
        await #expect(throws: LLMError.http(status: 401, message: message)) {
            _ = try await collect(provider.stream(request))
        }
    }

    @Test func rateLimitCarriesRetryAfter() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(status: 429, body: #"{"error":{"message":"Slow down"}}"#, headers: ["Retry-After": "7"]))
        let provider = try OpenAICompatibleProvider(configuration: LLMConfiguration(
            kind: .openAICompatible, baseURL: URL(string: "http://\(host)/v1")!, model: "m"
        ), session: session)
        await #expect(throws: LLMError.http(status: 429, message: "Slow down", retryAfter: 7)) {
            _ = try await collect(provider.stream(request))
        }
    }

    @Test func retryAfterHeaderFormats() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(HTTPStreaming.retryAfter("30", now: now) == 30)
        #expect(HTTPStreaming.retryAfter(" 2.5 ", now: now) == 2.5)
        #expect(HTTPStreaming.retryAfter("-1", now: now) == nil)
        #expect(HTTPStreaming.retryAfter("soon", now: now) == nil)
        // 1_700_000_000 is Tue, 14 Nov 2023 22:13:20 GMT.
        #expect(HTTPStreaming.retryAfter("Tue, 14 Nov 2023 22:14:20 GMT", now: now) == 60)
        #expect(HTTPStreaming.retryAfter("Tue, 14 Nov 2023 22:00:00 GMT", now: now) == 0)

        let url = URL(string: "https://example.test")!
        let withMilliseconds = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                                            headerFields: ["retry-after-ms": "1500", "Retry-After": "9"]))
        #expect(HTTPStreaming.retryAfter(from: withMilliseconds, now: now) == 1.5)
        let without = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: [:]))
        #expect(HTTPStreaming.retryAfter(from: without, now: now) == nil)
    }

    @Test func listsModels() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: #"{"object":"list","data":[{"id":"llama3.2"},{"id":"qwen3:8b"}]}"#))
        let provider = try OpenAICompatibleProvider(configuration: LLMConfiguration(
            kind: .openAICompatible, baseURL: URL(string: "http://\(host)/v1")!, model: "m"
        ), session: session)
        let models = try await provider.listModels()
        #expect(models.map(\.id) == ["llama3.2", "qwen3:8b"])
        #expect(StubURLProtocol.recorded(host).first?.0.url?.path == "/v1/models")
    }

    @Test func rejectsInvalidConfiguration() {
        #expect(throws: LLMError.self) {
            try OpenAICompatibleProvider(configuration: LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: "ftp://x")!, model: "m"))
        }
        #expect(throws: LLMError.self) {
            try OpenAICompatibleProvider(configuration: LLMConfiguration(kind: .openAICompatible, baseURL: URL(string: "http://x/v1")!, model: ""))
        }
    }
}

@Suite struct AnthropicProviderTests {
    private func provider(_ host: String, _ session: URLSession, fallback: Bool = false) throws -> AnthropicProvider {
        try AnthropicProvider(configuration: LLMConfiguration(
            kind: .anthropic, baseURL: URL(string: "https://\(host)")!, model: "claude-opus-5-5",
            apiKey: "sk-ant-test", effort: "low", serverSideFallback: fallback
        ), session: session)
    }

    @Test func streamsTextAndIgnoresThinking() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: """
            event: message_start
            data: {"type":"message_start","message":{"id":"msg_1","type":"message","usage":{"input_tokens":42,"output_tokens":1}}}

            event: content_block_start
            data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}

            event: ping
            data: {"type":"ping"}

            event: content_block_delta
            data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"你"}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"好"}}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}

            event: message_stop
            data: {"type":"message_stop"}

            """))
        let (text, finish) = try await collect(try provider(host, session).stream(request))
        #expect(text == "你好")
        #expect(finish == .finished(stopReason: "end_turn", usage: LLMUsage(inputTokens: 42, outputTokens: 12)))

        let (sent, body) = try #require(StubURLProtocol.recorded(host).first)
        #expect(sent.url?.path == "/v1/messages")
        #expect(sent.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
        #expect(sent.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(sent.value(forHTTPHeaderField: "anthropic-beta") == nil)
        let payload = try json(body)
        #expect(payload["model"] as? String == "claude-opus-5-5")
        #expect(payload["system"] as? String == "Translate to Chinese.")
        #expect(payload["max_tokens"] as? Int == 200)
        #expect(payload["stream"] as? Bool == true)
        #expect((payload["output_config"] as? [String: String]) == ["effort": "low"])
        // The 2026-10-21 version rejects temperature, so it must not be sent.
        #expect(payload["temperature"] == nil)
        #expect(payload["fallbacks"] == nil)
    }

    @Test func refusalIsReportedAsStopReason() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: """
            data: {"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{"output_tokens":0}}

            data: {"type":"message_stop"}

            """))
        let provider = try provider(host, session, fallback: true)
        await #expect(throws: LLMError.refused(nil)) { _ = try await provider.complete(request) }
        let (sent, body) = try #require(StubURLProtocol.recorded(host).first)
        #expect(sent.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        #expect(try json(body)["fallbacks"] as? String == "default")
    }

    @Test func streamErrorEventThrows() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: """
            data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}

            """))
        await #expect(throws: LLMError.http(status: 200, message: "Overloaded")) {
            _ = try await collect(try provider(host, session).stream(request))
        }
    }

    @Test func requiresAPIKeyAndDefaultsBaseURL() throws {
        #expect(throws: LLMError.self) {
            try AnthropicProvider(configuration: LLMConfiguration(kind: .anthropic, baseURL: nil, model: "claude-opus-5-5"))
        }
        let provider = try AnthropicProvider(configuration: LLMConfiguration(kind: .anthropic, baseURL: nil, model: "claude-opus-5-5", apiKey: "k"))
        #expect(provider.configuration.baseURL == AnthropicProvider.defaultBaseURL)
    }

    @Test func listsModels() async throws {
        let (host, session) = StubURLProtocol.session(reply: .init(body: #"{"data":[{"id":"claude-opus-5-5","display_name":"Claude Opus 5.5"}],"has_more":false}"#))
        let models = try await provider(host, session).listModels()
        #expect(models == [LLMModelInfo(id: "claude-opus-5-5", displayName: "Claude Opus 5.5")])
    }
}

@Suite struct AppleOnDeviceProviderTests {
    @Test func foldsMultipleMessagesIntoOnePrompt() {
        #expect(AppleOnDeviceProvider.prompt(for: [LLMMessage(role: .user, content: "Hi")]) == "Hi")
        #expect(AppleOnDeviceProvider.prompt(for: [
            LLMMessage(role: .user, content: "A"), LLMMessage(role: .assistant, content: "B"), LLMMessage(role: .user, content: "C"),
        ]) == "User: A\n\nAssistant: B\n\nUser: C")
    }
}
