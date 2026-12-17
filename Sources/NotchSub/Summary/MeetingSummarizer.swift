import Foundation
import os

/// Turns a meeting transcript into an overview, key points, decisions and action items with any `LLMProvider`.
///
/// 1. The transcript (unflagged sentences, see `SummaryTranscript`) is split into parts sized for the profile.
/// 2. Each part is sent on its own; the model returns JSON citing line ids (one retry when the JSON is unreadable).
/// 3. The parts' items are concatenated in meeting order, exact duplicates merged, cited line ids mapped back to
///    segment ids and times. The parts' overviews are merged by one more request (hierarchically for very long meetings).
///
/// Parts run one after another: gentle on local models and rate limits, and the progress reads naturally.
struct MeetingSummarizer: Sendable {
    struct Configuration: Sendable {
        /// English name of the language to write in (`LLMTranslator.englishName(for:)`), used in the prompt.
        var languageName: String
        var budget: SummaryPrompt.Budget
        var temperature: Double? = 0.2
    }

    struct Progress: Sendable, Equatable {
        var completed: Int
        var total: Int
    }

    struct Output: Sendable, Equatable {
        var overview: String
        var content: MeetingSummaryContent
        var chunkCount: Int
    }

    enum SummaryError: LocalizedError, Equatable {
        case emptyTranscript
        case emptyResult

        var errorDescription: String? {
            switch self {
            case .emptyTranscript: String(localized: "This meeting has no sentences to summarize.")
            case .emptyResult: String(localized: "The model returned an empty summary.")
            }
        }
    }

    let provider: any LLMProvider
    let configuration: Configuration
    private let logger = Logger(category: "summary")

    init(provider: any LLMProvider, configuration: Configuration) {
        self.provider = provider
        self.configuration = configuration
    }

    func summarize(_ transcript: SummaryTranscript, onProgress: @Sendable (Progress) -> Void = { _ in }) async throws -> Output {
        guard !transcript.isEmpty else { throw SummaryError.emptyTranscript }
        let chunks = transcript.chunks(budget: configuration.budget)
        let total = chunks.count + (chunks.count > 1 ? 1 : 0)
        onProgress(Progress(completed: 0, total: total))

        var content = MeetingSummaryContent()
        var overviews: [(range: String, overview: String)] = []
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let result = try await extract(chunk, part: index + 1, of: chunks.count, transcript: transcript)
            Self.append(result, from: chunk, to: &content)
            let overview = result.overview.trimmingCharacters(in: .whitespacesAndNewlines)
            if !overview.isEmpty { overviews.append((Self.range(of: chunk), overview)) }
            onProgress(Progress(completed: index + 1, total: total))
        }

        let overview: String
        if overviews.count > 1 {
            do {
                overview = try await mergeOverviews(overviews)
            } catch let error where !(error is CancellationError) && !Task.isCancelled {
                // The parts are done; a failed merge shouldn't throw them away.
                logger.error("Merging the part overviews failed: \(error.localizedDescription, privacy: .public)")
                overview = overviews.map(\.overview).joined(separator: "\n\n")
            }
        } else {
            overview = overviews.first?.overview ?? ""
        }
        onProgress(Progress(completed: total, total: total))
        if overview.isEmpty && content.isEmpty { throw SummaryError.emptyResult }
        return Output(overview: overview, content: content, chunkCount: chunks.count)
    }

    // MARK: - One part

    func extract(_ chunk: SummaryTranscript.Chunk, part: Int, of parts: Int, transcript: SummaryTranscript) async throws -> SummaryParser.ChunkResult {
        let request = LLMRequest(
            system: SummaryPrompt.chunkSystem(
                language: configuration.languageName, part: part, of: parts,
                range: Self.range(of: chunk), hasSpeakers: transcript.hasSpeakers
            ),
            messages: [LLMMessage(role: .user, content: SummaryPrompt.chunkUser(transcript: transcript.render(chunk.lines)))],
            maxOutputTokens: configuration.budget.maxOutputTokens,
            temperature: configuration.temperature
        )
        let first = try await call(request)
        do {
            return try SummaryParser.parse(first)
        } catch let error as SummaryParser.ParseError {
            logger.notice("Couldn’t parse the summary JSON (\(error.reason, privacy: .public)); retrying once")
            var retry = request
            retry.system += "\n\n" + SummaryPrompt.retryReminder
            return try SummaryParser.parse(try await call(retry))
        }
    }

    /// Maps the model's items to stored items: cited line ids become segment ids and a start time. Ids outside the
    /// part are dropped; an item left without any is pinned to the start of its part and marked approximate.
    static func append(_ result: SummaryParser.ChunkResult, from chunk: SummaryTranscript.Chunk, to content: inout MeetingSummaryContent) {
        merge(result.keyPoints.map { resolve($0, in: chunk) }, into: &content.keyPoints)
        merge(result.decisions.map { resolve($0, in: chunk) }, into: &content.decisions)
        merge(result.actionItems.map { resolve($0, in: chunk) }, into: &content.actionItems)
    }

    static func resolve(_ item: SummaryParser.Item, in chunk: SummaryTranscript.Chunk) -> MeetingSummaryItem {
        let byRef = Dictionary(chunk.lines.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<Int>()
        let lines = item.refs.filter { seen.insert($0).inserted }.compactMap { byRef[$0] }.sorted { $0.ref < $1.ref }
        if lines.isEmpty, let first = chunk.lines.first {
            return MeetingSummaryItem(text: item.text, owner: item.owner, due: item.due,
                                      segmentIds: [first.segmentId], startMs: first.startMs, approximate: true)
        }
        return MeetingSummaryItem(text: item.text, owner: item.owner, due: item.due,
                                  segmentIds: lines.map(\.segmentId), startMs: lines.map(\.startMs).min())
    }

    /// Appends items, folding in ones whose text matches an existing item (ignoring case, spaces and punctuation).
    static func merge(_ items: [MeetingSummaryItem], into list: inout [MeetingSummaryItem]) {
        for item in items {
            let key = dedupeKey(item.text)
            guard !key.isEmpty else { continue }
            if let index = list.firstIndex(where: { dedupeKey($0.text) == key }) {
                var existing = list[index]
                if existing.approximate && !item.approximate {
                    existing.segmentIds = item.segmentIds
                    existing.approximate = false
                } else if !item.approximate {
                    existing.segmentIds += item.segmentIds.filter { !existing.segmentIds.contains($0) }
                }
                existing.startMs = [existing.startMs, item.startMs].compactMap { $0 }.min()
                existing.owner = existing.owner ?? item.owner
                existing.due = existing.due ?? item.due
                list[index] = existing
            } else {
                list.append(item)
            }
        }
    }

    static func dedupeKey(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func range(of chunk: SummaryTranscript.Chunk) -> String {
        "\(TranscriptExporter.clock(chunk.startMs, withHours: false))–\(TranscriptExporter.clock(chunk.endMs, withHours: false))"
    }

    // MARK: - Merging overviews

    /// One request when the overviews fit the merge budget; otherwise groups of at least two are merged first and
    /// the results merged again, so any meeting length ends in one overview.
    func mergeOverviews(_ parts: [(range: String, overview: String)]) async throws -> String {
        if parts.count == 1 { return parts[0].overview }
        let user = SummaryPrompt.mergeUser(parts: parts)
        if parts.count <= 2 || SummaryTranscript.estimatedTokens(user) <= configuration.budget.mergeTokens {
            let request = LLMRequest(
                system: SummaryPrompt.mergeSystem(language: configuration.languageName),
                messages: [LLMMessage(role: .user, content: user)],
                maxOutputTokens: configuration.budget.maxOutputTokens,
                temperature: configuration.temperature
            )
            let text = Self.cleanText(try await call(request))
            guard !text.isEmpty else { throw SummaryError.emptyResult }
            return text
        }
        var groups: [[(range: String, overview: String)]] = [[]]
        var tokens = 0
        for part in parts {
            let cost = SummaryTranscript.estimatedTokens(part.overview) + 16
            if groups[groups.count - 1].count >= 2, tokens + cost > configuration.budget.mergeTokens {
                groups.append([])
                tokens = 0
            }
            groups[groups.count - 1].append(part)
            tokens += cost
        }
        if groups.count > 1, groups[groups.count - 1].count == 1 {
            groups[groups.count - 2] += groups.removeLast()
        }
        var merged: [(range: String, overview: String)] = []
        for group in groups {
            try Task.checkCancellation()
            let start = group.first!.range.components(separatedBy: "–").first ?? ""
            let end = group.last!.range.components(separatedBy: "–").last ?? ""
            merged.append(("\(start)–\(end)", try await mergeOverviews(group)))
        }
        return try await mergeOverviews(merged)
    }

    /// Plain-text answer: no thinking, code fences or wrapping quotes.
    static func cleanText(_ raw: String) -> String {
        var text = SummaryParser.stripThinking(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if text.hasSuffix("```") { text = String(text.dropLast(3)) }
        }
        return LLMTranslator.clean(text, final: true)
    }

    // MARK: - Requests

    /// Collects the whole answer within the budget's time limit. Refusals throw `LLMError.refused`.
    private func call(_ request: LLMRequest) async throws -> String {
        let provider = provider
        let timeout = configuration.budget.requestTimeout
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await provider.collect(request) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LLMError.timedOut
            }
            defer { group.cancelAll() }
            let text = try await group.next()!
            // A cancelled stream just ends early; don't mistake its partial text for an answer.
            try Task.checkCancellation()
            return text
        }
    }
}
