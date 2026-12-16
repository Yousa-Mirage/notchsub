import Foundation
import FoundationModels

/// The built-in on-device system model (Apple Intelligence). Zero configuration, fully offline, small context; suited to sentence-by-sentence translation.
struct AppleOnDeviceProvider: LLMProvider {
    static let modelID = "apple-on-device"

    /// Returns the reason if unavailable, `nil` if available.
    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case let .unavailable(reason):
            switch reason {
            case .deviceNotEligible: return String(localized: "This Mac does not support Apple Intelligence.")
            case .appleIntelligenceNotEnabled: return String(localized: "Apple Intelligence is turned off in System Settings.")
            case .modelNotReady: return String(localized: "The on-device model is still downloading or preparing.")
            @unknown default: return String(describing: reason)
            }
        }
    }

    func listModels() async throws -> [LLMModelInfo] {
        if let reason = Self.unavailableReason { throw LLMError.unavailable(reason) }
        return [LLMModelInfo(id: Self.modelID, displayName: "Apple Intelligence")]
    }

    /// The on-device model has no multi-turn message interface: earlier messages are merged into a single prompt.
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
                    // Snapshots are cumulative full text; convert them to increments here.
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
