import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct SpeakerExportTests {
    private let utc = TimeZone(identifier: "UTC")!

    /// A meeting with both channels: the other side asks, the user answers (translated only on the remote side),
    /// and one "me" sentence was flagged as echo.
    private func meeting() async throws -> (MeetingSession, [TranscriptLine]) {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil, at: start)
        let question = try #require(recorder.record(TranscriptSegment(text: "Can you hear me?", language: "en", start: 1, end: 2), at: start))
        recorder.recordTranslation(segmentId: question, engine: "apple", targetLanguage: "zh-Hans", text: "你能听到我吗？", latencyMs: 40, at: start)
        recorder.record(TranscriptSegment(text: "Yes, loud and clear.", language: "en", start: 2.5, end: 4), channel: .me, at: start)
        var echo = TranscriptSegment(text: "Can you hear me?", language: "en", start: 1.2, end: 2.1)
        echo.flags = [.echo]
        recorder.record(echo, channel: .me, at: start)
        recorder.end(at: start.addingTimeInterval(10))
        await recorder.flush()
        let session = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })
        let lines = try await database.writer.read { try AppDatabase.transcript($0, sessionId: session.id) }
        return (session, lines)
    }

    @Test func markdownLabelsSpeakersWhenTheMicrophoneWasTranscribed() async throws {
        let (session, lines) = try await meeting()
        let markdown = TranscriptExporter.markdown(session: session, lines: lines, timeZone: utc)
        #expect(markdown.hasSuffix("""
            **[00:01] Others:** Can you hear me?
            > 你能听到我吗？

            **[00:02] Me:** Yes, loud and clear.


            """))
        // The echo is hidden like other flagged sentences, and shown with its label on request.
        #expect(!markdown.contains("[00:01] Me:"))
        #expect(TranscriptExporter.markdown(session: session, lines: lines, includeFlagged: true, timeZone: utc)
            .contains("**[00:01] Me:** Can you hear me?"))
    }

    @Test func srtLabelsSpeakers() async throws {
        let (_, lines) = try await meeting()
        #expect(TranscriptExporter.srt(lines: lines) == """
            1
            00:00:01,000 --> 00:00:02,000
            Others: Can you hear me?
            你能听到我吗？

            2
            00:00:02,500 --> 00:00:04,000
            Me: Yes, loud and clear.


            """)
    }

    @Test func meetingsWithoutMicrophoneHaveNoLabels() async throws {
        let (session, lines) = try await meeting()
        let remoteOnly = lines.filter { $0.segment.channel == .remote }
        #expect(!remoteOnly.hasSpeakers(includeFlagged: true))
        #expect(TranscriptExporter.markdown(session: session, lines: remoteOnly, timeZone: utc).contains("**[00:01]** Can you hear me?"))
        #expect(TranscriptExporter.srt(lines: remoteOnly).contains("\nCan you hear me?\n"))
    }
}
