import Foundation

/// 通用 LLM 接口。翻译、摘要等调用方只依赖这个协议，不关心是哪家的模型、本地还是网络。
protocol LLMProvider: Sendable {
    /// 列出可用模型（用于设置页的下拉选择和"测试连接"）。
    func listModels() async throws -> [LLMModelInfo]
    /// 流式生成。取消迭代（或取消所在的 Task）会中止请求。
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error>
}

/// 接入方式。
enum LLMProviderKind: String, Codable, Sendable, CaseIterable {
    /// `POST {baseURL}/chat/completions`：Ollama、LM Studio、llama.cpp、vLLM、OpenAI、DeepSeek、OpenRouter……
    case openAICompatible
    /// Anthropic Messages API（Claude），直接用 HTTP 请求。
    case anthropic
    /// 系统自带的设备端模型（FoundationModels，需开启 Apple Intelligence）。
    case appleOnDevice
}

/// 调用一个 provider 所需的全部配置（来自 LLM profile，密钥从钥匙串取出后填入）。
struct LLMConfiguration: Sendable, Equatable {
    var kind: LLMProviderKind
    var baseURL: URL?
    var model: String
    var apiKey: String?
    /// 额外请求头（例如 OpenRouter 的 `HTTP-Referer`、自建代理的鉴权头）。
    var headers: [String: String] = [:]
    /// 两次收到数据之间允许的最长间隔。
    var timeout: TimeInterval = 30
    /// Anthropic：`output_config.effort`（`low`…`max`），`nil` 表示不发送。
    var effort: String?
    /// Anthropic：遇到拒答时由服务端自动换模型重试（`fallbacks: "default"`，beta）。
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
    /// 部分提供方不接受（Anthropic 的 2026-10-21 版本会直接报错），由适配器决定是否发送。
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
    /// 服务端返回了非 2xx 状态码。
    case http(status: Int, message: String)
    /// 模型拒绝回答（Anthropic 的 `stop_reason: "refusal"`、Apple 的安全限制等）。
    case refused(String?)
    /// 设备端模型不可用（未开启 Apple Intelligence、设备不支持、模型未就绪）。
    case unavailable(String)
    case invalidConfiguration(String)
    case invalidResponse(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case let .http(status, message): "HTTP \(status): \(message)"
        case let .refused(reason): "模型拒绝回答" + (reason.map { "（\($0)）" } ?? "")
        case let .unavailable(reason): "设备端模型不可用：\(reason)"
        case let .invalidConfiguration(reason): "LLM 配置有误：\(reason)"
        case let .invalidResponse(reason): "无法解析 LLM 的响应：\(reason)"
        case .timedOut: "LLM 请求超时"
        }
    }
}

extension LLMProvider {
    /// 等待完整输出。遇到拒答时抛出 `LLMError.refused`。
    func complete(_ request: LLMRequest) async throws -> String {
        var text = ""
        for try await event in stream(request) {
            switch event {
            case let .delta(piece): text += piece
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
