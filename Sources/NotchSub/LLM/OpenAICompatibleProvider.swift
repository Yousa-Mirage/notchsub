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
        _ = try HTTPStreaming.endpoint(configuration.baseURL, "")
        guard !configuration.model.isEmpty else { throw LLMError.invalidConfiguration("没有填写模型") }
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
        let url = try HTTPStreaming.endpoint(configuration.baseURL, "models")
        let request = try HTTPStreaming.jsonRequest(url: url, method: "GET", body: nil, headers: headers, timeout: configuration.timeout)
        let (data, response) = try await session.data(for: request)
        try HTTPStreaming.check(response, data: data)
        struct List: Decodable {
            struct Model: Decodable { var id: String }
            var data: [Model]
        }
        do {
            return try JSONDecoder().decode(List.self, from: data).data.map { LLMModelInfo(id: $0.id) }
        } catch {
            throw LLMError.invalidResponse(error.localizedDescription)
        }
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
        let urlRequest: URLRequest
        do {
            let url = try HTTPStreaming.endpoint(configuration.baseURL, "chat/completions")
            urlRequest = try HTTPStreaming.jsonRequest(url: url, body: requestBody(request), headers: headers, timeout: configuration.timeout)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let state = StreamState()
        return HTTPStreaming.dataLines(urlRequest, session: session) { data, continuation in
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
            if let error = chunk.error { throw LLMError.http(status: 200, message: error.message ?? "未知错误") }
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
