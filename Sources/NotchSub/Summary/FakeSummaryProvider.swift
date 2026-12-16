import Foundation

/// A stand-in model for `--summarize --fake` and tests: answers summary requests with JSON built from the transcript
/// lines it was given (first line a key point, lines with "will" or "decide" action items and decisions), and
/// merge requests with a fixed sentence. Sends nothing anywhere.
struct FakeSummaryProvider: LLMProvider {
    func listModels() async throws -> [LLMModelInfo] { [LLMModelInfo(id: "fake", displayName: "Fake")] }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let answer = Self.answer(request)
        return AsyncThrowingStream { continuation in
            continuation.yield(.delta(answer))
            continuation.yield(.finished(stopReason: "end_turn", usage: nil))
            continuation.finish()
        }
    }

    static func answer(_ request: LLMRequest) -> String {
        let message = request.messages.last?.content ?? ""
        if !message.hasPrefix("Transcript:") {
            let parts = message.components(separatedBy: "\n\n").count
            return "Merged overview of \(parts) parts."
        }
        let lines = message.split(separator: "\n").compactMap { line -> (Int, String)? in
            guard let match = line.firstMatch(of: #/^\[(\d+)\] \S+ (?:(?:Me|Others): )?(.*)$/#), let ref = Int(match.output.1) else { return nil }
            return (ref, String(match.output.2))
        }
        func items(_ keyword: String) -> [[String: Any]] {
            lines.filter { $0.1.localizedCaseInsensitiveContains(keyword) }.prefix(3).map { ["text": $0.1, "lines": [$0.0]] }
        }
        let object: [String: Any] = [
            "overview": "Lines \(lines.first?.0 ?? 0)–\(lines.last?.0 ?? 0) of the meeting.",
            "key_points": lines.prefix(1).map { ["text": $0.1, "lines": [$0.0]] },
            "decisions": items("decide"),
            "action_items": items("will"),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return "```json\n" + String(decoding: data, as: UTF8.self) + "\n```"
    }
}
