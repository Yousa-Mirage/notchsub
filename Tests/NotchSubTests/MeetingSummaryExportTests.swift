import Foundation
import Testing
@testable import NotchSub

@Suite struct MeetingSummaryExportTests {
    private let content = MeetingSummaryContent(
        keyPoints: [MeetingSummaryItem(text: "A", segmentIds: [UUID()], startMs: 1000)],
        decisions: [],
        actionItems: [MeetingSummaryItem(text: "B", owner: "Me", due: "Friday", segmentIds: [UUID(), UUID()], startMs: 0, approximate: true)]
    )

    private func record(_ session: MeetingSession) -> MeetingSummaryRecord {
        MeetingSummaryRecord(
            id: UUID(), sessionId: session.id, createdAt: Date(), finishedAt: nil, status: .running, error: nil,
            profileId: UUID(), profileName: "Ollama", model: "qwen3", language: "zh-Hans",
            promptVersion: SummaryPrompt.version, chunkCount: nil, overview: nil, content: nil
        )
    }

    private func lines(_ texts: [(String, Int)], session: UUID) -> [TranscriptLine] {
        texts.map { text, seconds in
            TranscriptLine(segment: SegmentRecord(
                id: UUID(), sessionId: session, channel: .remote, startMs: seconds * 1000, endMs: seconds * 1000 + 1000,
                original: text, language: "en", flags: [], revision: .live, createdAt: Date()
            ), translation: nil)
        }
    }

    @Test func markdownExportIncludesTheSummary() throws {
        let session = MeetingSession(
            id: UUID(), startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: nil, title: "Weekly", sourceLanguage: nil,
            targetLanguage: nil, asrEngine: "whisper", asrModel: nil, audioPath: nil, notes: nil
        )
        var summary = record(session)
        summary.status = .done
        summary.overview = "We agreed on the plan."
        summary.content = content
        let markdown = TranscriptExporter.markdown(
            session: session, lines: lines([("Hi.", 5)], session: session.id), summary: summary, timeZone: TimeZone(identifier: "UTC")!
        )
        #expect(markdown.contains("## Summary\n\nWe agreed on the plan.\n\n### Key Points\n\n- A [00:01]\n\n### Action Items\n\n- [ ] B (Me, Friday) [~00:00]\n\n## Transcript\n\n**[00:05]** Hi."))
        #expect(!markdown.contains("### Decisions"))
        let plain = TranscriptExporter.markdown(session: session, lines: [], timeZone: TimeZone(identifier: "UTC")!)
        #expect(!plain.contains("## Summary"))
    }
}
