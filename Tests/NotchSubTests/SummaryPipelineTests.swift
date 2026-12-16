import Foundation
import Testing
@testable import NotchSub

private let sessionId = UUID()

private func segment(_ text: String, at seconds: Int, channel: SegmentChannel = .remote, flags: SegmentFlags = [], session: UUID = sessionId) -> SegmentRecord {
    SegmentRecord(
        id: UUID(), sessionId: session, channel: channel, startMs: seconds * 1000, endMs: seconds * 1000 + 3000,
        original: text, language: "en", flags: flags, revision: .live, createdAt: Date()
    )
}

private func lines(_ segments: [SegmentRecord]) -> [TranscriptLine] {
    segments.map { TranscriptLine(segment: $0, translation: nil) }
}

private let budget = SummaryPrompt.Budget(
    chunkTokens: 1000, chunkDuration: .seconds(600), maxOutputTokens: 512, requestTimeout: .seconds(5), mergeTokens: 1000
)

private func configuration(_ budget: SummaryPrompt.Budget = budget) -> MeetingSummarizer.Configuration {
    .init(languageName: "Chinese (Simplified)", budget: budget)
}

// MARK: - Transcript and chunks

@Suite struct SummaryTranscriptTests {
    @Test func dropsFlaggedAndEmptySentencesAndNumbersTheRest() {
        let transcript = SummaryTranscript(lines: lines([
            segment("Hello everyone.", at: 0),
            segment("Thank you.", at: 2, flags: [.possibleHallucination]),
            segment("  ", at: 3),
            segment("Hello everyone.", at: 4, channel: .me, flags: [.echo]),
            segment("Let's start.", at: 5),
        ]))
        #expect(transcript.lines.map(\.text) == ["Hello everyone.", "Let's start."])
        #expect(transcript.lines.map(\.ref) == [1, 2])
        // The only "me" sentence is an echo, so the meeting has no speakers to tell apart.
        #expect(!transcript.hasSpeakers)
        #expect(transcript.render(transcript.lines) == "[1] 00:00 Hello everyone.\n[2] 00:05 Let's start.")
    }

    @Test func labelsSpeakersWhenTheMicrophoneWasTranscribed() {
        let transcript = SummaryTranscript(lines: lines([
            segment("Can you send the report?", at: 0),
            segment("Sure, I will send it today.", at: 3725, channel: .me),
        ]))
        #expect(transcript.hasSpeakers)
        #expect(transcript.render(transcript.lines) == "[1] 00:00 Others: Can you send the report?\n[2] 1:02:05 Me: Sure, I will send it today.")
    }

    @Test func estimatesTokensForWideAndNarrowScripts() {
        #expect(SummaryTranscript.estimatedTokens("abcd") == 1)
        #expect(SummaryTranscript.estimatedTokens("abcde") == 2)
        #expect(SummaryTranscript.estimatedTokens("你好世界") == 4)
        #expect(SummaryTranscript.estimatedTokens("") == 0)
    }

    @Test func splitsByTokenBudget() {
        // Each line is about 30 tokens, so 9 lines fit 300 tokens.
        let text = String(repeating: "word ", count: 22)
        let transcript = SummaryTranscript(lines: lines((0 ..< 40).map { segment(text, at: $0) }))
        let perLine = SummaryTranscript.estimatedTokens(transcript.render(transcript.lines[0])) + 1
        #expect(300 / perLine == 9)
        var small = budget
        small.chunkTokens = 300
        let chunks = transcript.chunks(budget: small)
        #expect(chunks.map(\.lines.count) == [9, 9, 9, 9, 4])
        #expect(chunks.flatMap(\.lines) == transcript.lines)
        for chunk in chunks {
            #expect(SummaryTranscript.estimatedTokens(transcript.render(chunk.lines)) <= 300)
        }
    }

    @Test func splitsByDurationAndFoldsASmallTail() {
        // One short sentence a minute for 25 minutes; 10-minute parts.
        let transcript = SummaryTranscript(lines: lines((0 ..< 25).map { segment("Point \($0).", at: $0 * 60) }))
        let chunks = transcript.chunks(budget: budget)
        #expect(chunks.map(\.lines.count) == [10, 10, 5])
        #expect(chunks[1].startMs == 600_000)
        // A 1-minute tail joins the previous part.
        let tail = SummaryTranscript(lines: lines((0 ..< 21).map { segment("Point \($0).", at: $0 * 60) }))
        #expect(tail.chunks(budget: budget).map(\.lines.count) == [10, 11])
    }

    @Test func aSentenceLargerThanTheBudgetGetsItsOwnPart() {
        let huge = String(repeating: "x", count: 8000)
        let transcript = SummaryTranscript(lines: lines([segment("Before.", at: 0), segment(huge, at: 5), segment("After.", at: 10)]))
        var small = budget
        small.chunkTokens = 500
        let chunks = transcript.chunks(budget: small)
        #expect(chunks.map(\.lines.count) == [1, 1, 1])
        #expect(SummaryTranscript(lines: []).chunks(budget: budget).isEmpty)
    }

    @Test func budgetsFollowTheProfileKind() throws {
        let presets = Dictionary(uniqueKeysWithValues: LLMPreset.all.map { ($0.id, $0.makeProfile()) })
        let apple = SummaryPrompt.budget(for: try #require(presets["apple"]))
        let local = SummaryPrompt.budget(for: try #require(presets["ollama"]))
        let remote = SummaryPrompt.budget(for: try #require(presets["anthropic"]))
        #expect(apple.chunkTokens < local.chunkTokens)
        #expect(local.chunkTokens < remote.chunkTokens)
        #expect(apple.chunkDuration < local.chunkDuration)
        #expect(local.chunkDuration == .seconds(600))
    }
}

// MARK: - Parsing

@Suite struct SummaryParserTests {
    private let valid = #"{"overview": "We planned the release.", "key_points": [{"text": "Release in May", "lines": [1, 2]}], "decisions": [{"text": "Ship on the 5th", "lines": [3]}], "action_items": [{"text": "Write notes", "owner": "Anna", "due": null, "lines": [4]}]}"#

    @Test func parsesTheRequestedShape() throws {
        let result = try SummaryParser.parse(valid)
        #expect(result.overview == "We planned the release.")
        #expect(result.keyPoints == [.init(text: "Release in May", refs: [1, 2])])
        #expect(result.decisions == [.init(text: "Ship on the 5th", refs: [3])])
        #expect(result.actionItems == [.init(text: "Write notes", owner: "Anna", due: nil, refs: [4])])
    }

    @Test(arguments: [
        "```json\n{JSON}\n```",
        "Here is the summary:\n{JSON}\nLet me know if you need more.",
        "<think>The user wants {braces} and JSON.</think>\n{JSON}",
        "```\n{JSON}\n```\n",
    ])
    func findsTheObjectInsideFencesProseAndThinking(wrapper: String) throws {
        let result = try SummaryParser.parse(wrapper.replacingOccurrences(of: "{JSON}", with: valid))
        #expect(result.overview == "We planned the release.")
        #expect(result.actionItems.first?.owner == "Anna")
    }

    @Test func toleratesTrailingCommasKeyVariantsAndLooseReferences() throws {
        let raw = """
        {"Overview": "Short.", "keyPoints": ["A bare point", {"point": "B", "lines": "[7]"},],
         "Action Items": [{"task": "C", "assignee": "none", "deadline": "Friday", "refs": ["L3", "4-6"]},],}
        """
        let result = try SummaryParser.parse(raw)
        #expect(result.overview == "Short.")
        #expect(result.keyPoints == [.init(text: "A bare point", refs: []), .init(text: "B", refs: [7])])
        #expect(result.decisions.isEmpty)
        #expect(result.actionItems == [.init(text: "C", owner: nil, due: "Friday", refs: [3, 4, 5, 6])])
    }

    @Test func bracesInsideStringsDoNotEndTheObject() throws {
        let result = try SummaryParser.parse(#"{"overview": "Use {curly} \"quotes\" here", "key_points": []} trailing }"#)
        #expect(result.overview == #"Use {curly} "quotes" here"#)
    }

    @Test(arguments: [
        "Sorry, I can't summarize this.",
        #"{"overview": "Cut off in the mid"#,
        #"{"foo": 1}"#,
        "<think>never finished {",
        "[1, 2, 3]",
    ])
    func rejectsAnswersWithoutTheExpectedObject(raw: String) {
        #expect(throws: SummaryParser.ParseError.self) { try SummaryParser.parse(raw) }
    }
}

// MARK: - Merging

@Suite struct SummaryMergeTests {
    private let transcript = SummaryTranscript(lines: lines((0 ..< 6).map { segment("Line \($0).", at: $0 * 10) }))

    @Test func mapsReferencesToSegmentsAndPinsUncitedItemsToTheirPart() {
        let chunk = SummaryTranscript.Chunk(lines: Array(transcript.lines[2 ..< 5]))
        let cited = MeetingSummarizer.resolve(.init(text: "A", refs: [5, 4, 4, 99, 1]), in: chunk)
        #expect(cited.segmentIds == [transcript.lines[3].segmentId, transcript.lines[4].segmentId])
        #expect(cited.startMs == 30_000)
        #expect(!cited.approximate)
        let uncited = MeetingSummarizer.resolve(.init(text: "B", refs: [99]), in: chunk)
        #expect(uncited.segmentIds == [transcript.lines[2].segmentId])
        #expect(uncited.startMs == 20_000)
        #expect(uncited.approximate)
    }

    @Test func foldsDuplicatesAcrossPartsKeepingAllSources() {
        let first = SummaryTranscript.Chunk(lines: Array(transcript.lines[0 ..< 3]))
        let second = SummaryTranscript.Chunk(lines: Array(transcript.lines[3 ..< 6]))
        var content = MeetingSummaryContent()
        MeetingSummarizer.append(.init(overview: "", keyPoints: [.init(text: "Budget is tight", refs: [2])], decisions: [],
                                       actionItems: [.init(text: "Send the deck", refs: [])]), from: first, to: &content)
        MeetingSummarizer.append(.init(overview: "", keyPoints: [.init(text: "budget is tight!", refs: [5]), .init(text: "Hiring", refs: [6])],
                                       decisions: [], actionItems: [.init(text: "Send the deck.", owner: "Me", refs: [4])]), from: second, to: &content)
        #expect(content.keyPoints.map(\.text) == ["Budget is tight", "Hiring"])
        #expect(content.keyPoints[0].segmentIds == [transcript.lines[1].segmentId, transcript.lines[4].segmentId])
        #expect(content.keyPoints[0].startMs == 10_000)
        // An approximate reference gives way to a real one.
        #expect(content.actionItems.count == 1)
        #expect(content.actionItems[0].segmentIds == [transcript.lines[3].segmentId])
        #expect(!content.actionItems[0].approximate)
        #expect(content.actionItems[0].owner == "Me")
    }
}

// MARK: - Summarizer

@Suite struct MeetingSummarizerTests {
    private func answer(for request: LLMRequest, overview: String = "Overview") -> String {
        let refs = request.messages[0].content.matches(of: #/\[(\d+)\]/#).compactMap { Int($0.output.1) }
        return #"{"overview": "\#(overview) \#(refs.first ?? 0)", "key_points": [{"text": "Point \#(refs.first ?? 0)", "lines": [\#(refs.first ?? 0)]}], "decisions": [], "action_items": [{"text": "Task \#(refs.last ?? 0)", "owner": null, "due": null, "lines": [\#(refs.last ?? 0)]}]}"#
    }

    private func transcript(minutes: Int) -> SummaryTranscript {
        SummaryTranscript(lines: lines((0 ..< minutes).map { segment("Minute \($0).", at: $0 * 60, channel: $0 % 2 == 0 ? .remote : .me) }))
    }

    @Test func singlePartNeedsOneRequest() async throws {
        let provider = ScriptedProvider { request, _ in .text("```json\n" + #"{"overview": "Short meeting.", "key_points": [], "decisions": [{"text": "Go", "lines": [2]}], "action_items": []}"# + "\n```") }
        let meeting = transcript(minutes: 3)
        let output = try await MeetingSummarizer(provider: provider, configuration: configuration()).summarize(meeting)
        #expect(output.overview == "Short meeting.")
        #expect(output.chunkCount == 1)
        #expect(output.content.decisions.map(\.segmentIds) == [[meeting.lines[1].segmentId]])
        #expect(output.content.decisions.first?.startMs == 60_000)
        let request = try #require(provider.requests.first)
        #expect(provider.requests.count == 1)
        #expect(request.system.contains("Write every text value in Chinese (Simplified)"))
        #expect(request.system.contains("\"Me\" is the person taking these notes"))
        #expect(!request.system.contains("This is part"))
        #expect(request.messages[0].content.contains("[2] 01:00 Me: Minute 1."))
        #expect(request.maxOutputTokens == 512)
    }

    @Test func longMeetingsAreSplitAndTheOverviewsMerged() async throws {
        let provider = ScriptedProvider { [self] request, _ in
            request.system.hasPrefix("You combine") ? .text("“One merged overview.”") : .text(answer(for: request))
        }
        let progress = ProgressLog()
        let output = try await MeetingSummarizer(provider: provider, configuration: configuration())
            .summarize(transcript(minutes: 25)) { progress.append($0) }
        #expect(output.chunkCount == 3)
        #expect(provider.requests.count == 4)
        #expect(provider.requests[1].system.contains("This is part 2 of 3 of the meeting (10:00–19:03)"))
        let merge = try #require(provider.requests.last)
        #expect(merge.messages[0].content.contains("Part 3 (20:00–24:03):\nOverview 21"))
        #expect(output.overview == "One merged overview.")
        #expect(output.content.keyPoints.map(\.text) == ["Point 1", "Point 11", "Point 21"])
        #expect(output.content.actionItems.map(\.startMs) == [540_000, 1_140_000, 1_440_000])
        #expect(progress.values.map(\.completed) == [0, 1, 2, 3, 4])
        #expect(progress.values.allSatisfy { $0.total == 4 })
    }

    @Test func retriesOnceOnUnreadableJSON() async throws {
        let provider = ScriptedProvider { [self] request, index in
            index == 0 ? .text("Sure! Here are the notes: key points are...") : .text(answer(for: request))
        }
        let output = try await MeetingSummarizer(provider: provider, configuration: configuration()).summarize(transcript(minutes: 2))
        #expect(output.overview == "Overview 1")
        #expect(provider.requests.count == 2)
        #expect(provider.requests[1].system.hasSuffix(SummaryPrompt.retryReminder))
        #expect(provider.requests[1].messages == provider.requests[0].messages)
    }

    @Test func failsAfterTheRetryIsUnreadableToo() async {
        let provider = ScriptedProvider { _, _ in .text("no json here") }
        await #expect(throws: SummaryParser.ParseError.self) {
            try await MeetingSummarizer(provider: provider, configuration: configuration()).summarize(transcript(minutes: 2))
        }
        #expect(provider.requests.count == 2)
    }

    @Test func refusalsAndErrorsFailTheSummary() async {
        let refusing = ScriptedProvider { _, _ in .refusal }
        await #expect(throws: LLMError.refused(nil)) {
            try await MeetingSummarizer(provider: refusing, configuration: configuration()).summarize(transcript(minutes: 2))
        }
        let failing = ScriptedProvider { _, _ in .failure(LLMError.http(status: 500, message: "boom")) }
        await #expect(throws: LLMError.http(status: 500, message: "boom")) {
            try await MeetingSummarizer(provider: failing, configuration: configuration()).summarize(transcript(minutes: 2))
        }
        await #expect(throws: MeetingSummarizer.SummaryError.emptyTranscript) {
            try await MeetingSummarizer(provider: failing, configuration: configuration()).summarize(SummaryTranscript(lines: []))
        }
    }

    @Test func aSlowModelTimesOut() async {
        let provider = ScriptedProvider { [self] request, _ in .text(answer(for: request)) }
        provider.delay = .seconds(10)
        var quick = budget
        quick.requestTimeout = .milliseconds(100)
        await #expect(throws: LLMError.timedOut) {
            try await MeetingSummarizer(provider: provider, configuration: configuration(quick)).summarize(transcript(minutes: 2))
        }
    }

    @Test func aFailedMergeFallsBackToThePartOverviews() async throws {
        let provider = ScriptedProvider { [self] request, _ in
            request.system.hasPrefix("You combine") ? .failure(LLMError.timedOut) : .text(answer(for: request))
        }
        let output = try await MeetingSummarizer(provider: provider, configuration: configuration()).summarize(transcript(minutes: 15))
        #expect(output.overview == "Overview 1\n\nOverview 11")
    }

    @Test func veryLongMeetingsMergeOverviewsInRounds() async throws {
        let provider = ScriptedProvider { [self] request, _ in
            if request.system.hasPrefix("You combine") {
                let parts = request.messages[0].content.components(separatedBy: "\n\n").count
                return .text("Merged \(parts).")
            }
            return .text(answer(for: request, overview: String(repeating: "long overview ", count: 40)))
        }
        var tight = budget
        tight.mergeTokens = 400
        // 120 minutes in 10-minute parts: 12 overviews of ~140 tokens each, merged a few at a time.
        let output = try await MeetingSummarizer(provider: provider, configuration: configuration(tight)).summarize(transcript(minutes: 120))
        #expect(output.chunkCount == 12)
        let merges = provider.requests.filter { $0.system.hasPrefix("You combine") }
        #expect(merges.count > 1)
        #expect(output.overview.hasPrefix("Merged"))
    }

    @Test func cancellationStopsTheRun() async {
        let provider = ScriptedProvider { [self] request, _ in .text(answer(for: request)) }
        provider.delay = .seconds(5)
        let task = Task {
            try await MeetingSummarizer(provider: provider, configuration: configuration()).summarize(transcript(minutes: 25))
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(provider.requests.count == 1)
    }

    @Test func theFakeProviderRunsThePipeline() async throws {
        let meeting = SummaryTranscript(lines: lines([
            segment("We decide to move the launch.", at: 0), segment("I will update the plan.", at: 10, channel: .me),
        ]))
        let output = try await MeetingSummarizer(provider: FakeSummaryProvider(), configuration: configuration()).summarize(meeting)
        #expect(output.content.decisions.map(\.text) == ["We decide to move the launch."])
        #expect(output.content.actionItems.map(\.segmentIds) == [[meeting.lines[1].segmentId]])
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [MeetingSummarizer.Progress] = []
    func append(_ value: MeetingSummarizer.Progress) { lock.withLock { _values.append(value) } }
    var values: [MeetingSummarizer.Progress] { lock.withLock { _values } }
}
