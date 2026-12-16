import Foundation
import FoundationModels

/// 系统自带的设备端模型（Apple Intelligence）。零配置、完全离线，上下文较小，适合逐句翻译。
struct AppleOnDeviceProvider: LLMProvider {
    static let modelID = "apple-on-device"

    /// 不可用时返回原因，可用时返回 `nil`。
    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case let .unavailable(reason):
            switch reason {
            case .deviceNotEligible: return L("This Mac does not support Apple Intelligence.")
            case .appleIntelligenceNotEnabled: return L("Apple Intelligence is turned off in System Settings.")
            case .modelNotReady: return L("The on-device model is still downloading or preparing.")
            @unknown default: return String(describing: reason)
            }
        }
    }

    func listModels() async throws -> [LLMModelInfo] {
        if let reason = Self.unavailableReason { throw LLMError.unavailable(reason) }
        return [LLMModelInfo(id: Self.modelID, displayName: "Apple Intelligence")]
    }

    /// 设备端模型没有多轮消息接口：把之前的消息并入同一段提示词。
    static func prompt(for messages: [LLMMessage]) -> String {
        guard messages.count > 1 else { return messages.first?.content ?? "" }
        return messages.map { "\($0.role == .user ? "User" : "Assistant"): \($0.content)" }.joined(separator: "\n\n")
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let reason = Self.unavailableReason { throw LLMError.unavailable(reason) }
                    let session = LanguageModelSession(instructions: request.system.isEmpty ? nil : request.system)
                    let options = GenerationOptions(temperature: request.temperature, maximumResponseTokens: request.maxOutputTokens)
                    // 快照是累积的全文，这里换算成增量。
                    var emitted = ""
                    for try await snapshot in session.streamResponse(to: Self.prompt(for: request.messages), options: options) {
                        let text = snapshot.content
                        if text.hasPrefix(emitted) {
                            let piece = String(text.dropFirst(emitted.count))
                            if !piece.isEmpty { continuation.yield(.delta(piece)) }
                        }
                        emitted = text
                    }
                    continuation.yield(.finished(stopReason: "end_turn", usage: nil))
                    continuation.finish()
                } catch let error as LanguageModelSession.GenerationError {
                    if case .guardrailViolation = error {
                        continuation.finish(throwing: LLMError.refused(error.localizedDescription))
                    } else {
                        continuation.finish(throwing: error)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
