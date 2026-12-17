import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct AppDatabaseTests {
    private func makeSession(_ database: AppDatabase) throws -> MeetingSession {
        let session = MeetingSession(
            id: UUID(), startedAt: Date(), endedAt: nil, title: nil,
            sourceLanguage: "en", targetLanguage: "zh-Hans",
            asrEngine: "whisper", asrModel: "small", audioPath: nil, notes: nil
        )
        try database.writer.write { try session.insert($0) }
        return session
    }

    private func makeSegment(_ session: MeetingSession, _ text: String, at ms: Int, flags: SegmentFlags = []) -> SegmentRecord {
        SegmentRecord(
            id: UUID(), sessionId: session.id, channel: .remote, startMs: ms, endMs: ms + 1000,
            original: text, language: "en", flags: flags, revision: .live, createdAt: Date()
        )
    }

    @Test func roundTripsRecords() throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let segment = makeSegment(session, "Hello world", at: 0, flags: [.possibleHallucination, .repetitive])
        let translation = TranslationRecord(
            segmentId: segment.id, engine: "apple", model: "", targetLanguage: "zh-Hans",
            text: "你好，世界", latencyMs: 120, createdAt: Date()
        )
        try database.writer.write { db in
            try segment.insert(db)
            try translation.insert(db)
        }

        try database.writer.read { db in
            let fetched = try #require(try SegmentRecord.fetchOne(db, id: segment.id))
            #expect(fetched.original == "Hello world")
            #expect(fetched.flags == [.possibleHallucination, .repetitive])
            #expect(fetched.channel == .remote)
            let segmentCount = try SegmentRecord.filter(Column("sessionId") == session.id.uuidString).fetchCount(db)
            #expect(segmentCount == 1)
            let texts = try TranslationRecord.fetchAll(db).map(\.text)
            #expect(texts == ["你好，世界"])
            // UUIDs are stored as uppercase strings, so foreign keys can be joined directly in SQL.
            let stored = try String.fetchOne(db, sql: "SELECT sessionId FROM segments")
            #expect(stored == session.id.uuidString)
        }
    }

    @Test func translationUpsertReplacesSameEngineAndModel() throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let segment = makeSegment(session, "Hi", at: 0)
        try database.writer.write { db in
            try segment.insert(db)
            var translation = TranslationRecord(
                segmentId: segment.id, engine: "apple", model: "", targetLanguage: "zh-Hans",
                text: "嗨", latencyMs: nil, createdAt: Date()
            )
            try translation.upsert(db)
            translation.text = "你好"
            try translation.upsert(db)
            try TranslationRecord(
                segmentId: segment.id, engine: "llm:local", model: "qwen", targetLanguage: "zh-Hans",
                text: "您好", latencyMs: nil, createdAt: Date()
            ).upsert(db)
        }
        let texts = try database.writer.read { db in
            try TranslationRecord.order(Column("engine")).fetchAll(db).map(\.text)
        }
        #expect(texts == ["你好", "您好"])
    }

    @Test func deletingSessionCascades() throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let segment = makeSegment(session, "Bye", at: 0)
        try database.writer.write { db in
            try segment.insert(db)
            try TranslationRecord(
                segmentId: segment.id, engine: "apple", model: "", targetLanguage: "zh-Hans",
                text: "再见", latencyMs: nil, createdAt: Date()
            ).insert(db)
            _ = try session.delete(db)
        }
        let counts = try database.writer.read { db in
            [
                try SegmentRecord.fetchCount(db),
                try TranslationRecord.fetchCount(db),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM segments_fts") ?? -1,
            ]
        }
        #expect(counts == [0, 0, 0])
    }

    @Test func trigramIndexFindsChineseSubstrings() throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let segment = makeSegment(session, "The billing service migration finished", at: 0)
        try database.writer.write { db in
            try segment.insert(db)
            try TranslationRecord(
                segmentId: segment.id, engine: "apple", model: "", targetLanguage: "zh-Hans",
                text: "计费服务的迁移已经完成", latencyMs: nil, createdAt: Date()
            ).insert(db)
        }
        try database.writer.read { db in
            let zh = try Int.fetchOne(db, sql: "SELECT count(*) FROM translations_fts WHERE translations_fts MATCH ?", arguments: ["\"服务的迁移\""])
            #expect(zh == 1)
            let en = try Int.fetchOne(db, sql: "SELECT count(*) FROM segments_fts WHERE segments_fts MATCH ?", arguments: ["\"illing serv\""])
            #expect(en == 1)
            // trigram cannot match search terms shorter than 3 characters, so search must fall back to LIKE for short terms.
            let short = try Int.fetchOne(db, sql: "SELECT count(*) FROM translations_fts WHERE translations_fts MATCH ?", arguments: ["\"迁移\""])
            #expect(short == 0)
        }
    }

    @Test func diskDatabaseUsesWAL() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchsub-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.openOnDisk(at: directory.appendingPathComponent("test.sqlite"))
        let mode = try database.writer.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
        #expect(mode == "wal")
        _ = try makeSession(database)
        // Migrations are not run again on reopen.
        let reopened = try AppDatabase.openOnDisk(at: directory.appendingPathComponent("test.sqlite"))
        let sessionCount = try reopened.writer.read { try MeetingSession.fetchCount($0) }
        #expect(sessionCount == 1)
    }

    /// The one-column foreign key indexes are gone, and the queries that used them use the longer indexes instead.
    @Test func redundantForeignKeyIndexesAreDropped() throws {
        let database = try AppDatabase.inMemory()
        try database.writer.read { db in
            let names = try ["segments", "translations", "summaries"].flatMap { try db.indexes(on: $0).map(\.name) }
            #expect(!names.contains("segments_on_sessionId"))
            #expect(!names.contains("translations_on_segmentId"))
            #expect(!names.contains("summaries_on_sessionId"))
            #expect(names.contains("segments_on_session_start"))
            #expect(names.contains("summaries_on_session_created"))

            func plan(_ sql: String) throws -> String {
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: ["x"])
                    .map { $0["detail"] as String }.joined(separator: "\n")
            }
            let count = try plan("SELECT count(*) FROM segments WHERE sessionId = ?")
            #expect(count.contains("segments_on_session_start"))
            let translations = try plan("""
                SELECT translations.* FROM translations JOIN segments ON segments.id = translations.segmentId
                WHERE segments.sessionId = ?
                """)
            #expect(translations.contains("segments_on_session_start"))
            #expect(translations.contains("sqlite_autoindex_translations_1"))
            #expect(!translations.contains("SCAN"))
            let summaries = try plan("SELECT * FROM summaries WHERE sessionId = ? ORDER BY createdAt DESC")
            #expect(summaries.contains("summaries_on_session_created"))
        }
    }

    /// Deleting a session still cascades to its sentences and their translations.
    @Test func deletingASessionCascadesWithoutTheDroppedIndexes() throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let segment = makeSegment(session, "Hello", at: 0)
        try database.writer.write { db in
            try segment.insert(db)
            try TranslationRecord(
                segmentId: segment.id, engine: "apple", model: "", targetLanguage: "zh-Hans",
                text: "你好", latencyMs: nil, createdAt: Date()
            ).insert(db)
            _ = try session.delete(db)
            #expect(try SegmentRecord.fetchCount(db) == 0)
            #expect(try TranslationRecord.fetchCount(db) == 0)
        }
    }
}
