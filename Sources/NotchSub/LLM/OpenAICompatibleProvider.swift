import Foundation

/// OpenAI-compatible Chat Completions API.
///
/// Covers local Ollama (`http://localhost:11434/v1`), LM Studio (`http://localhost:1234/v1`),
/// llama.cpp server, vLLM, as well as OpenAI, DeepSeek, OpenRouter, Groq and various self-hosted proxies.
/// The base URL should include the version prefix (usually `/v1`).
struct OpenAICompatibleProvider: LLMProvider {
    let configuration: LLMConfiguration
    let session: URLSession

    init(configuration: LLMConfiguration, session: URLSession = .shared) throws {
        try HTTPStreaming.validate(configuration)
        self.configuration = configuration
        self.session = session
    }

    private var headers: [String: String] {
        var headers = configuration.headers
        if let key = configuration.apiKey, !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        return headers
    }

    func listModels() async throws -> [LLMModelInfo] {
        struct List: Decodable {
            struct Model: Decodable { var id: String }
            var data: [Model]
        }
        let url = try HTTPStreaming.endpoint(configuration.baseURL, "models")
        let list = try await HTTPStreaming.getJSON(List.self, from: url, headers: headers, timeout: configuration.timeout, session: session)
        return list.data.map { LLMModelInfo(id: $0.id) }
    }

    func requestBody(_ request: LLMRequest) -> [String: Any] {
        var messages: [[String: Any]] = []
        if !request.system.isEmpty { messages.append(["role": "system", "content": request.system]) }
        messages += request.messages.map { ["role": $0.role.rawValue, "content": $0.content] }
        var body: [String: Any] = [
            "model": configuration.model,
            "messages": messages,
            "max_tokens": request.maxOutputTokens,
            "stream": true,
        ]
        if let temperature = request.temperature { body["temperature"] = temperature }
        return body
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let state = StreamState()
        return HTTPStreaming.dataLines({
            let url = try HTTPStreaming.endpoint(configuration.baseURL, "chat/completions")
            return try HTTPStreaming.jsonRequest(url: url, body: requestBody(request), headers: headers, timeout: configuration.timeout)
        }, session: session) { data, continuation in
            if data == "[DONE]" {
                continuation.yield(.finished(stopReason: state.finishReason, usage: state.usage))
                return false
            }
            let chunk: Chunk
            do {
                chunk = try JSONDecoder().decode(Chunk.self, from: Data(data.utf8))
            } catch {
                throw LLMError.invalidResponse(String(data.prefix(200)))
            }
            if let error = chunk.error { throw LLMError.http(status: 200, message: error.message ?? String(localized: "Unknown error")) }
            if let usage = chunk.usage {
                state.usage = LLMUsage(inputTokens: usage.prompt_tokens, outputTokens: usage.completion_tokens)
            }
            for choice in chunk.choices ?? [] {
                // A reasoning model's thinking process (`reasoning_content`) is not emitted.
                if let content = choice.delta?.content, !content.isEmpty { continuation.yield(.delta(content)) }
                if let reason = choice.finish_reason { state.finishReason = reason }
            }
            return true
        } endOfStream: { continuation in
            continuation.yield(.finished(stopReason: state.finishReason, usage: state.usage))
        }
    }

    private final class StreamState: @unchecked Sendable {
        var finishReason: String?
        var usage: LLMUsage?
    }

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { var content: String? }
            var delta: Delta?
            var finish_reason: String?
        }

        struct Usage: Decodable {
            var prompt_tokens: Int?
            var completion_tokens: Int?
        }

        struct ErrorBody: Decodable { var message: String? }

        var choices: [Choice]?
        var usage: Usage?
        var error: ErrorBody?
    }
}
