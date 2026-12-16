import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct MeetingHistoryTests {
    private let utc = TimeZone(identifier: "UTC")!

    /// Two meetings: the first has two sentences (the second is flagged) and the first sentence has two translations; the second has one Chinese sentence.
    private func populated() async throws -> (AppDatabase, MeetingSession, MeetingSession) {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        let start = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: "large-v3", at: start)
        let first = try #require(recorder.record(TranscriptSegment(text: "We migrated the billing service.", language: "en", start: 1.5, end: 4), at: start))
        var flagged = TranscriptSegment(text: "Thank you.", language: "en", start: 3725, end: 3726.2)
        flagged.flags = [.possibleHallucination]
        recorder.record(flagged, at: start)
        recorder.recordTranslation(segmentId: first, engine: "apple", targetLanguage: "zh-Hans", text: "我们迁移了计费服务。", latencyMs: 50, at: start)
        recorder.recordTranslation(segmentId: first, engine: "llm:local", model: "qwen", targetLanguage: "zh-Hans", text: "我们完成了计费服务的迁移。", latencyMs: 900, at: start.addingTimeInterval(1))
        recorder.end(at: start.addingTimeInterval(3730))
        recorder.begin(originSeconds: 0, sourceLanguage: "zh", targetLanguage: "en", asrEngine: "whisper", asrModel: nil, at: start.addingTimeInterval(86400))
        recorder.record(TranscriptSegment(text: "下周发布新版本 100%", language: "zh", start: 0, end: 2))
        recorder.end()
        await recorder.flush()
        let sessions = try await database.writer.read { try MeetingSession.order(Column("startedAt")).fetchAll($0) }
        return (database, sessions[0], sessions[1])
    }

    @Test func summariesAreNewestFirstWithCountsAndUnflaggedPreview() async throws {
        let (database, older, newer) = try await populated()
        let summaries = try await database.writer.read { try AppDatabase.sessionSummaries($0) }
        #expect(summaries.map(\.id) == [newer.id, older.id])
        #expect(summaries.map(\.segmentCount) == [1, 2])
        #expect(summaries[1].firstLine == "We migrated the billing service.")
        let only = try await database.writer.read { try AppDatabase.sessionSummaries($0, only: [older.id]) }
        #expect(only.map(\.id) == [older.id])
        let none = try await database.writer.read { try AppDatabase.sessionSummaries($0, only: []) }
        #expect(none.isEmpty)
    }

    @Test func transcriptUsesLatestTranslation() async throws {
        let (database, older, _) = try await populated()
        let lines = try await database.writer.read { try AppDatabase.transcript($0, sessionId: older.id) }
        #expect(lines.map(\.segment.original) == ["We migrated the billing service.", "Thank you."])
        #expect(lines[0].translation?.text == "我们完成了计费服务的迁移。")
        #expect(lines[1].translation == nil)
    }

    @Test(arguments: [
        ("billing", true, false),   // FTS, English source text
        ("BILLING", true, false),   // case-insensitive
        ("计费服务", true, false),   // FTS, matches a translation
        ("迁移", true, false),       // two characters: LIKE fallback
        ("发布", false, true),
        ("100%", false, true),      // special characters in FTS
        ("0%", false, true),        // escaping % in LIKE
        ("_", false, false),        // escaping _ in LIKE
        ("\"quote", false, false),
        ("nothing here", false, false),
    ])
    func search(query: String, inOlder: Bool, inNewer: Bool) async throws {
        let (database, older, newer) = try await populated()
        let hits = try #require(try await database.writer.read { try AppDatabase.search($0, query) })
        #expect(hits.sessionIds.contains(older.id) == inOlder)
        #expect(hits.sessionIds.contains(newer.id) == inNewer)
        #expect(hits.segmentIds.count == [inOlder, inNewer].filter { $0 }.count)
    }

    @Test func emptySearchDoesNotFilter() async throws {
        let (database, _, _) = try await populated()
        let hits = try await database.writer.read { try AppDatabase.search($0, "  ") }
        #expect(hits == nil)
    }

    @Test func markdownExport() async throws {
        let (database, older, _) = try await populated()
        let lines = try await database.writer.read { try AppDatabase.transcript($0, sessionId: older.id) }
        let markdown = TranscriptExporter.markdown(session: older, lines: lines, timeZone: utc)
        #expect(markdown == """
            # 2027-01-15 08:00

            - 2027-01-15 08:00
            - 1:02:10
            - en → zh-Hans
            - whisper / large-v3

            **[00:01]** We migrated the billing service.
            > 我们完成了计费服务的迁移。


            """)
        let withFlagged = TranscriptExporter.markdown(session: older, lines: lines, includeFlagged: true, timeZone: utc)
        #expect(withFlagged.contains("**[1:02:05]** Thank you."))
    }

    @Test func srtExport() async throws {
        let (database, older, _) = try await populated()
        let lines = try await database.writer.read { try AppDatabase.transcript($0, sessionId: older.id) }
        #expect(TranscriptExporter.srt(lines: lines, includeFlagged: true) == """
            1
            00:00:01,500 --> 00:00:04,000
            We migrated the billing service.
            我们完成了计费服务的迁移。

            2
            01:02:05,000 --> 01:02:06,200
            Thank you.


            """)
        #expect(!TranscriptExporter.srt(lines: lines, includeTranslation: false).contains("迁移"))
    }

    @Test func fileNameAndTitle() {
        var session = MeetingSession(
            id: UUID(), startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: nil, title: nil,
            sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil, audioPath: nil, notes: nil
        )
        #expect(TranscriptExporter.fileName(for: session, timeZone: utc) == "2027-01-15 08-00")
        session.title = "Sync: Q1/Q2"
        #expect(TranscriptExporter.fileName(for: session) == "Sync- Q1-Q2")
        #expect(TranscriptExporter.title(of: session) == "Sync: Q1/Q2")
    }

    @Test func deleteRenameAndBackup() async throws {
        let (database, older, newer) = try await populated()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notchsub-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("a.aac")
        FileManager.default.createFile(atPath: audio.path, contents: Data([0]))
        var withAudio = older
        withAudio.audioPath = "a.aac"

        try database.deleteSession(withAudio, audioDirectory: directory)
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        try database.rename(sessionId: newer.id, to: "  Weekly sync ")
        let (sessions, segmentCount, translationCount) = try await database.writer.read { db in
            (try MeetingSession.fetchAll(db), try SegmentRecord.fetchCount(db), try TranslationRecord.fetchCount(db))
        }
        #expect(sessions.map(\.id) == [newer.id])
        #expect(sessions[0].title == "Weekly sync")
        #expect(segmentCount == 1)
        #expect(translationCount == 0)
        try database.rename(sessionId: newer.id, to: "   ")
        let cleared = try await database.writer.read { try MeetingSession.fetchOne($0)?.title }
        #expect(cleared == nil)

        let backup = directory.appendingPathComponent("backup.sqlite")
        FileManager.default.createFile(atPath: backup.path, contents: Data("old".utf8))
        try database.backup(to: backup)
        let restored = try DatabaseQueue(path: backup.path)
        let restoredCount = try await restored.read { try MeetingSession.fetchCount($0) }
        #expect(restoredCount == 1)
    }
}
