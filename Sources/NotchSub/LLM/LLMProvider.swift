import Foundation

/// Generic LLM interface. Callers such as translation and summarization depend only on this protocol, regardless of whose model it is or whether it is local or remote.
protocol LLMProvider: Sendable {
    /// Lists available models (used for the dropdown in Settings and "Test connection").
    func listModels() async throws -> [LLMModelInfo]
    /// Streaming generation. Cancelling the iteration (or the enclosing Task) aborts the request.
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error>
}

/// Integration type.
enum LLMProviderKind: String, Codable, Sendable, CaseIterable {
    /// `POST {baseURL}/chat/completions`: Ollama, LM Studio, llama.cpp, vLLM, OpenAI, DeepSeek, OpenRouter...
    case openAICompatible
    /// Anthropic Messages API (Claude), via direct HTTP requests.
    case anthropic
    /// The built-in on-device system model (FoundationModels; requires Apple Intelligence to be enabled).
    case appleOnDevice
}

/// All configuration needed to call a provider (from an LLM profile; the key is read from the keychain and filled in).
struct LLMConfiguration: Sendable, Equatable {
    var kind: LLMProviderKind
    var baseURL: URL?
    var model: String
    var apiKey: String?
    /// Extra request headers (e.g. OpenRouter's `HTTP-Referer`, auth headers for self-hosted proxies).
    var headers: [String: String] = [:]
    /// Maximum allowed interval between two chunks of received data.
    var timeout: TimeInterval = 30
    /// Anthropic: `output_config.effort` (`low`…`max`); `nil` means do not send it.
    var effort: String?
    /// Anthropic: on refusal, the server automatically retries with another model (`fallbacks: "default"`, beta).
    var serverSideFallback = false
}

struct LLMMessage: Sendable, Equatable {
    enum Role: String, Sendable { case user, assistant }
    var role: Role
    var content: String
}

struct LLMRequest: Sendable, Equatable {
    var system: String
    var messages: [LLMMessage]
    var maxOutputTokens: Int
    /// Some providers do not accept it (Anthropic's 2026-10-21 version errors out outright), so the adapter decides whether to send it.
    var temperature: Double?
}

struct LLMUsage: Sendable, Equatable {
    var inputTokens: Int?
    var outputTokens: Int?
}

enum LLMEvent: Sendable, Equatable {
    case delta(String)
    case finished(stopReason: String?, usage: LLMUsage?)
}

struct LLMModelInfo: Sendable, Equatable, Identifiable {
    var id: String
    var displayName: String?
}

enum LLMError: LocalizedError, Equatable {
    /// The server returned a non-2xx status code. `retryAfter` (seconds) comes from the `Retry-After` header, when the server sent one
    /// (typically with 429 and 503).
    case http(status: Int, message: String, retryAfter: TimeInterval? = nil)
    /// The model refused to answer (Anthropic's `stop_reason: "refusal"`, Apple's safety restrictions, etc.).
    case refused(String?)
    /// The on-device model is unavailable (Apple Intelligence not enabled, device unsupported, model not ready).
    case unavailable(String)
    case invalidConfiguration(String)
    case invalidResponse(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case let .http(status, message, _): "HTTP \(status): \(message)"
        case let .refused(reason): reason.map { String(localized: "The model declined to answer (\($0))") } ?? String(localized: "The model declined to answer")
        case let .unavailable(reason): String(localized: "The on-device model is unavailable: \(reason)")
        case let .invalidConfiguration(reason): String(localized: "AI service settings problem: \(reason)")
        case let .invalidResponse(reason): String(localized: "Couldn’t read the AI service’s response: \(reason)")
        case .timedOut: String(localized: "The AI service didn’t answer in time")
        }
    }
}

extension LLMProvider {
    /// Waits for the complete output. Throws `LLMError.refused` on refusal.
    func complete(_ request: LLMRequest) async throws -> String {
        try await collect(request)
    }

    /// Streams the request and returns the complete output; `onText` receives the text accumulated so far
    /// after every delta. Throws `LLMError.refused` on refusal.
    func collect(_ request: LLMRequest, onText: (String) -> Void = { _ in }) async throws -> String {
        var text = ""
        for try await event in stream(request) {
            switch event {
            case let .delta(piece):
                text += piece
                onText(text)
            case let .finished(stopReason, _):
                if stopReason == "refusal" { throw LLMError.refused(nil) }
            }
        }
        return text
    }
}

enum LLMProviders {
    static func make(_ configuration: LLMConfiguration, session: URLSession = .shared) throws -> any LLMProvider {
        switch configuration.kind {
        case .openAICompatible:
            return try OpenAICompatibleProvider(configuration: configuration, session: session)
        case .anthropic:
            return try AnthropicProvider(configuration: configuration, session: session)
        case .appleOnDevice:
            return AppleOnDeviceProvider()
        }
    }
}
