import Foundation

/// Reads the JSON a model returned for one part of the transcript, forgivingly: models wrap it in code fences, add a
/// sentence before or after, think out loud in `<think>` tags, leave trailing commas, rename keys slightly, or cite
/// lines as `"12"`, `"[12]"` or `"L12"`.
enum SummaryParser {
    struct Item: Equatable, Sendable {
        var text: String
        var owner: String?
        var due: String?
        /// Line ids (`SummaryTranscript.Line.ref`) as cited by the model; not yet validated.
        var refs: [Int]
    }

    struct ChunkResult: Equatable, Sendable {
        var overview: String
        var keyPoints: [Item]
        var decisions: [Item]
        var actionItems: [Item]
    }

    struct ParseError: LocalizedError, Equatable {
        var reason: String
        var errorDescription: String? { String(localized: "The model’s answer wasn’t valid JSON: \(reason)") }
    }

    static func parse(_ raw: String) throws -> ChunkResult {
        let text = stripThinking(raw)
        guard let json = extractObject(text) else { throw ParseError(reason: "no JSON object") }
        let object: Any
        if let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.json5Allowed]) {
            object = parsed
        } else if let parsed = try? JSONSerialization.jsonObject(with: Data(removingTrailingCommas(json).utf8)) {
            object = parsed
        } else {
            throw ParseError(reason: "malformed JSON")
        }
        guard let dictionary = object as? [String: Any] else { throw ParseError(reason: "not an object") }
        let fields = Dictionary(dictionary.map { (normalizedKey($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        let result = ChunkResult(
            overview: string(fields["overview"] ?? fields["summary"]) ?? "",
            keyPoints: items(fields["keypoints"] ?? fields["points"]),
            decisions: items(fields["decisions"]),
            actionItems: items(fields["actionitems"] ?? fields["actions"] ?? fields["todos"])
        )
        let knownKeys = ["overview", "summary", "keypoints", "points", "decisions", "actionitems", "actions", "todos"]
        guard knownKeys.contains(where: { fields[$0] != nil }) else { throw ParseError(reason: "none of the expected keys") }
        return result
    }

    /// Removes `<think>…</think>` blocks; an unclosed one runs to the end of the text.
    static func stripThinking(_ raw: String) -> String {
        var text = raw
        while let open = text.range(of: "<think>") {
            if let close = text.range(of: "</think>", range: open.upperBound ..< text.endIndex) {
                text.removeSubrange(open.lowerBound ..< close.upperBound)
            } else {
                text.removeSubrange(open.lowerBound ..< text.endIndex)
            }
        }
        return text
    }

    /// The first balanced `{ … }` in the text, skipping braces inside strings. Code fences and prose around it are
    /// ignored this way. Returns the rest of the text from the first `{` when it never closes (cut off), so the
    /// caller fails to parse it and retries.
    static func extractObject(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return String(text[start ... index]) }
            }
            index = text.index(after: index)
        }
        return String(text[start...])
    }

    static func removingTrailingCommas(_ json: String) -> String {
        json.replacing(#/,\s*([}\]])/#) { String($0.output.1) }
    }

    /// `key_points`, `keyPoints` and `Key Points` all become `keypoints`.
    private static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter }
    }

    private static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let empty = ["", "null", "none", "n/a", "-", "无", "無", "なし"]
            return empty.contains(trimmed.lowercased()) ? nil : trimmed
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private static func items(_ value: Any?) -> [Item] {
        guard let array = value as? [Any] else {
            // A single item given as a bare string or object.
            if value is String || value is [String: Any] { return items([value!]) }
            return []
        }
        return array.compactMap { element -> Item? in
            if let text = string(element) { return Item(text: text, refs: []) }
            guard let object = element as? [String: Any] else { return nil }
            let fields = Dictionary(object.map { (normalizedKey($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
            guard let text = string(fields["text"] ?? fields["item"] ?? fields["task"] ?? fields["point"] ?? fields["decision"] ?? fields["description"])
            else { return nil }
            let refs = fields["lines"] ?? fields["line"] ?? fields["refs"] ?? fields["sources"] ?? fields["ids"]
            return Item(
                text: text,
                owner: string(fields["owner"] ?? fields["assignee"]),
                due: string(fields["due"] ?? fields["deadline"] ?? fields["duedate"]),
                refs: lineRefs(refs)
            )
        }
    }

    /// Line ids from `12`, `"12"`, `"[12]"`, `"L12"`, `"12-14"` (a range) or an array of those.
    static func lineRefs(_ value: Any?) -> [Int] {
        switch value {
        case let number as NSNumber:
            return [number.intValue]
        case let text as String:
            let numbers = text.matches(of: #/\d+/#).compactMap { Int($0.output) }
            if numbers.count == 2, text.contains("-") || text.contains("–"), numbers[0] < numbers[1], numbers[1] - numbers[0] <= 50 {
                return Array(numbers[0] ... numbers[1])
            }
            return numbers
        case let array as [Any]:
            return array.flatMap { lineRefs($0) }
        default:
            return []
        }
    }
}
