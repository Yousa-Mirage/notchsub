import Foundation
import Testing
@testable import NotchSub

/// A provider whose answers come from a script; records every request.
final class ScriptedProvider: LLMProvider, @unchecked Sendable {
    enum Answer {
        case text(String)
        case refusal
        case failure(Error)
    }

    var delay: Duration = .zero
    private let script: @Sendable (LLMRequest, Int) -> Answer
    private let lock = NSLock()
    private var _requests: [LLMRequest] = []
    var requests: [LLMRequest] { lock.withLock { _requests } }

    init(_ script: @escaping @Sendable (LLMRequest, Int) -> Answer) {
        self.script = script
    }

    func listModels() async throws -> [LLMModelInfo] { [] }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let index = lock.withLock {
            _requests.append(request)
            return _requests.count - 1
        }
        let answer = script(request, index)
        let delay = delay
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await Task.sleep(for: delay)
                    switch answer {
                    case let .text(text):
                        continuation.yield(.delta(text))
                        continuation.yield(.finished(stopReason: "end_turn", usage: nil))
                    case .refusal:
                        continuation.yield(.finished(stopReason: "refusal", usage: nil))
                    case let .failure(error):
                        throw error
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
