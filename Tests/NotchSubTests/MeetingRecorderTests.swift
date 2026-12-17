import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct MeetingRecorderTests {
    private func segment(_ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
        TranscriptSegment(text: text, language: "en", start: start, end: end)
    }

    @Test func hasSessionsOnceAMeetingWasRecorded() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try !database.hasSessions())
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        recorder.record(segment("Hello.", 0, 1))
        recorder.end()
        await recorder.flush()
        #expect(try database.hasSessions())
    }

    @Test func recordsSessionSegmentsAndTranslations() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 100, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: "small")
        let first = try #require(recorder.record(segment("Hello.", 100.5, 101.25)))
        var thanks = segment("Thank you.", 102, 103)
        thanks.flags = [.possibleHallucination]
        recorder.record(thanks)
        recorder.recordTranslation(segmentId: first, engine: "apple", targetLanguage: "zh-Hans", text: "你好。", latencyMs: 80)
        recorder.end()
        await recorder.flush()

        let (sessions, segments, translations) = try await database.writer.read { db in
            (try MeetingSession.fetchAll(db),
             try SegmentRecord.order(Column("startMs")).fetchAll(db),
             try TranslationRecord.fetchAll(db))
        }
        #expect(sessions.count == 1)
        #expect(sessions[0].endedAt != nil)
        #expect(sessions[0].asrModel == "small")
        // Times are relative to the session start (originSeconds = 100).
        #expect(segments.map(\.startMs) == [500, 2000])
        #expect(segments.map(\.endMs) == [1250, 3000])
        #expect(segments[1].flags == [.possibleHallucination])
        #expect(translations.map(\.text) == ["你好。"])
        #expect(translations[0].latencyMs == 80)
        #expect(recorder.currentSession == nil)
    }

    @Test func emptySessionIsDeletedAndRecordWithoutSessionIsIgnored() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        #expect(recorder.record(segment("orphan", 0, 1)) == nil)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        recorder.end()
        await recorder.flush()
        let count = try await database.writer.read { try MeetingSession.fetchCount($0) }
        #expect(count == 0)
    }

    @Test func beginTwiceKeepsTheSameSession() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        let id = recorder.currentSession?.id
        recorder.begin(originSeconds: 50, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        #expect(recorder.currentSession?.id == id)
        recorder.record(segment("a", 1, 2))
        recorder.end()
        await recorder.flush()
        let starts = try await database.writer.read { try Int.fetchAll($0, sql: "SELECT startMs FROM segments") }
        #expect(starts == [1000])
    }

    @Test func closesUnfinishedSessionsOnLaunch() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        recorder.record(segment("kept", 0, 1), at: Date(timeIntervalSince1970: 2_000))
        await recorder.flush()
        // Another session that never had a sentence written (simulates an abnormal exit).
        let empty = MeetingRecorder(database: database)
        empty.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        await empty.flush()

        try database.closeUnfinishedSessions()
        let sessions = try await database.writer.read { try MeetingSession.fetchAll($0) }
        #expect(sessions.count == 1)
        #expect(sessions[0].endedAt == Date(timeIntervalSince1970: 2_000))
    }
}

@Suite struct MeetingRecorderChannelTests {
    @Test func recordsBothChannelsOnTheSessionTimeline() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 10, sourceLanguage: "en", targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        recorder.record(TranscriptSegment(text: "Can you hear me?", language: "en", start: 12, end: 13.5))
        let mine = try #require(recorder.record(
            TranscriptSegment(text: "Yes, loud and clear.", language: "en", start: 14, end: 15.25), channel: .me
        ))
        recorder.end()
        await recorder.flush()

        let segments = try await database.writer.read { try SegmentRecord.order(Column("startMs")).fetchAll($0) }
        #expect(segments.map(\.channel) == [.remote, .me])
        #expect(segments.map(\.startMs) == [2000, 4000])
        #expect(segments[1].id == mine)
    }

    @Test func addFlagsKeepsExistingFlags() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        var segment = TranscriptSegment(text: "Thank you.", language: "en", start: 0, end: 1)
        segment.flags = [.possibleHallucination]
        let id = try #require(recorder.record(segment, channel: .me))
        recorder.addFlags(.echo, to: id)
        await recorder.flush()

        let flags = try await database.writer.read { try SegmentRecord.fetchOne($0, key: id)?.flags }
        #expect(flags == [.possibleHallucination, .echo])
    }
}
