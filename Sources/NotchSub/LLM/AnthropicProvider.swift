import Foundation

/// Anthropic Messages API (Claude). Swift has no official SDK, so it uses direct HTTP requests.
///
/// - API version `2026-10-21`: this version does not accept `temperature`, so it is never sent.
/// - `effort`: short tasks such as translation use `low` to cut latency.
/// - Refusal: `stop_reason: "refusal"` is reported as is, and the caller falls back (translation falls back to Apple translation).
///   With `serverSideFallback` on, the server first retries with another model (beta, supported only by the official Anthropic API).
struct AnthropicProvider: LLMProvider {
    static let apiVersion = "2026-10-21"
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    static let defaultBaseURL = URL(string: "https://api.anthropic.com")!
    static let defaultModel = "claude-opus-5-5"

    let configuration: LLMConfiguration
    let session: URLSession

    init(configuration: LLMConfiguration, session: URLSession = .shared) throws {
        var configuration = configuration
        if configuration.baseURL == nil { configuration.baseURL = Self.defaultBaseURL }
        _ = try HTTPStreaming.endpoint(configuration.baseURL, "")
        guard !configuration.model.isEmpty else { throw LLMError.invalidConfiguration("没有填写模型") }
        guard let key = configuration.apiKey, !key.isEmpty else { throw LLMError.invalidConfiguration("没有填写 API 密钥") }
        self.configuration = configuration
        self.session = session
    }

    private var headers: [String: String] {
        var headers = configuration.headers
        headers["x-api-key"] = configuration.apiKey ?? ""
        headers["anthropic-version"] = Self.apiVersion
        if configuration.serverSideFallback { headers["anthropic-beta"] = Self.fallbackBeta }
        return headers
    }

    func listModels() async throws -> [LLMModelInfo] {
        let url = try HTTPStreaming.endpoint(configuration.baseURL, "v1/models")
        let request = try HTTPStreaming.jsonRequest(url: url, method: "GET", body: nil, headers: headers, timeout: configuration.timeout)
        let (data, response) = try await session.data(for: request)
        try HTTPStreaming.check(response, data: data)
        struct List: Decodable {
            struct Model: Decodable {
                var id: String
                var display_name: String?
            }

            var data: [Model]
        }
        do {
            return try JSONDecoder().decode(List.self, from: data).data.map { LLMModelInfo(id: $0.id, displayName: $0.display_name) }
        } catch {
            throw LLMError.invalidResponse(error.localizedDescription)
        }
    }

    func requestBody(_ request: LLMRequest) -> [String: Any] {
        var body: [String: Any] = [
            "model": configuration.model,
            "max_tokens": request.maxOutputTokens,
            "messages": request.messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "stream": true,
        ]
        if !request.system.isEmpty { body["system"] = request.system }
        if let effort = configuration.effort, !effort.isEmpty { body["output_config"] = ["effort": effort] }
        if configuration.serverSideFallback { body["fallbacks"] = "default" }
        return body
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let urlRequest: URLRequest
        do {
            let url = try HTTPStreaming.endpoint(configuration.baseURL, "v1/messages")
            urlRequest = try HTTPStreaming.jsonRequest(url: url, body: requestBody(request), headers: headers, timeout: configuration.timeout)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let state = StreamState()
        return HTTPStreaming.dataLines(urlRequest, session: session) { data, continuation in
            let event: Event
            do {
                event = try JSONDecoder().decode(Event.self, from: Data(data.utf8))
            } catch {
                throw LLMError.invalidResponse(String(data.prefix(200)))
            }
            switch event.type {
            case "message_start":
                state.inputTokens = event.message?.usage?.input_tokens
            case "content_block_delta":
                // Take only the body text; thinking content (`thinking_delta`) is not emitted.
                if event.delta?.type == "text_delta", let text = event.delta?.text, !text.isEmpty {
                    continuation.yield(.delta(text))
                }
            case "message_delta":
                if let reason = event.delta?.stop_reason { state.stopReason = reason }
                if let output = event.usage?.output_tokens { state.outputTokens = output }
            case "message_stop":
                continuation.yield(.finished(stopReason: state.stopReason, usage: state.usage))
                return false
            case "error":
                throw LLMError.http(status: 200, message: event.error?.message ?? "未知错误")
            default:
                break // ping, content_block_start/stop, etc.
            }
            return true
        } endOfStream: { continuation in
            continuation.yield(.finished(stopReason: state.stopReason, usage: state.usage))
        }
    }

    private final class StreamState: @unchecked Sendable {
        var stopReason: String?
        var inputTokens: Int?
        var outputTokens: Int?
        var usage: LLMUsage { LLMUsage(inputTokens: inputTokens, outputTokens: outputTokens) }
    }

    private struct Event: Decodable {
        struct Usage: Decodable {
            var input_tokens: Int?
            var output_tokens: Int?
        }

        struct Message: Decodable { var usage: Usage? }

        struct Delta: Decodable {
            var type: String?
            var text: String?
            var stop_reason: String?
        }

        struct ErrorBody: Decodable {
            var type: String?
            var message: String?
        }

        var type: String
        var message: Message?
        var delta: Delta?
        var usage: Usage?
        var error: ErrorBody?
    }
}
