import Foundation
import GRDB

/// One row of the meeting list: the session itself + sentence count + first sentence (for preview).
struct SessionListItem: Identifiable, Equatable, Sendable, FetchableRecord {
    var session: MeetingSession
    var segmentCount: Int
    var firstLine: String?

    var id: UUID { session.id }

    init(row: Row) throws {
        session = try MeetingSession(row: row)
        segmentCount = row["segmentCount"]
        firstLine = row["firstLine"]
    }
}

/// One sentence in a meeting record: the source text + its latest translation.
struct TranscriptLine: Identifiable, Equatable, Sendable {
    var segment: SegmentRecord
    var translation: TranslationRecord?

    var id: UUID { segment.id }

    /// See `SegmentRecord.isUsable`.
    var isUsable: Bool { segment.isUsable }
}

extension SegmentRecord {
    /// A sentence that counts: not flagged (suspected hallucination, low confidence, repetition, echo) and not blank.
    /// Only these are listed by default, exported by default and summarized.
    var isUsable: Bool {
        flags.isEmpty && !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension Sequence<TranscriptLine> {
    /// Whether the lines include the user's own ("me") sentences, so speakers need telling apart. With
    /// `includeFlagged` false only usable sentences count.
    func hasSpeakers(includeFlagged: Bool) -> Bool {
        contains { $0.segment.channel == .me && (includeFlagged || $0.isUsable) }
    }
}

/// A search result: the matching session and sentence.
struct SearchHits: Equatable, Sendable {
    var sessionIds: Set<UUID> = []
    var segmentIds: Set<UUID> = []
}

extension AppDatabase {
    /// All sessions, newest first. When `only` is not `nil`, returns only those sessions.
    static func sessionListItems(_ db: Database, only ids: Set<UUID>? = nil) throws -> [SessionListItem] {
        var sql = """
            SELECT sessions.*,
                (SELECT count(*) FROM segments WHERE sessionId = sessions.id) AS segmentCount,
                (SELECT original FROM segments WHERE sessionId = sessions.id AND flags = 0
                 ORDER BY startMs LIMIT 1) AS firstLine
            FROM sessions
            """
        var arguments = StatementArguments()
        if let ids {
            guard !ids.isEmpty else { return [] }
            sql += " WHERE id IN (\(databaseQuestionMarks(count: ids.count)))"
            arguments = StatementArguments(ids.map(\.uuidString))
        }
        sql += " ORDER BY startedAt DESC"
        return try SessionListItem.fetchAll(db, sql: sql, arguments: arguments)
    }

    /// All sentences of a meeting (in time order), each with its latest translation.
    static func transcript(_ db: Database, sessionId: UUID) throws -> [TranscriptLine] {
        let segments = try SegmentRecord
            .filter(Column("sessionId") == sessionId.uuidString)
            .order(Column("startMs"), Column("createdAt"))
            .fetchAll(db)
        let translations = try TranslationRecord.fetchAll(db, sql: """
            SELECT translations.* FROM translations
            JOIN segments ON segments.id = translations.segmentId
            WHERE segments.sessionId = ?
            ORDER BY translations.createdAt
            """, arguments: [sessionId.uuidString])
        var latest: [UUID: TranslationRecord] = [:]
        for translation in translations { latest[translation.segmentId] = translation }
        return segments.map { TranscriptLine(segment: $0, translation: latest[$0.id]) }
    }

    /// Searches source text and translations. Terms of at least 3 characters use FTS5 (trigram); shorter ones use LIKE.
    /// An empty search term returns `nil` (no filtering).
    static func search(_ db: Database, _ query: String) throws -> SearchHits? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        let rows: [Row]
        if term.unicodeScalars.count >= 3 {
            // The whole search term becomes one FTS5 string (double quotes inside double quotes must be doubled), matched as a substring.
            let pattern = "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            rows = try Row.fetchAll(db, sql: """
                SELECT segments.id, segments.sessionId FROM segments
                JOIN segments_fts ON segments_fts.rowid = segments.rowid
                WHERE segments_fts MATCH ?
                UNION
                SELECT segments.id, segments.sessionId FROM segments
                JOIN translations ON translations.segmentId = segments.id
                JOIN translations_fts ON translations_fts.rowid = translations.rowid
                WHERE translations_fts MATCH ?
                """, arguments: [pattern, pattern])
        } else {
            let escaped = term
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let like = "%\(escaped)%"
            rows = try Row.fetchAll(db, sql: """
                SELECT id, sessionId FROM segments WHERE original LIKE ? ESCAPE '\\'
                UNION
                SELECT segments.id, segments.sessionId FROM segments
                JOIN translations ON translations.segmentId = segments.id
                WHERE translations.text LIKE ? ESCAPE '\\'
                """, arguments: [like, like])
        }
        var hits = SearchHits()
        for row in rows {
            if let id = UUID(uuidString: row["id"]) { hits.segmentIds.insert(id) }
            if let id = UUID(uuidString: row["sessionId"]) { hits.sessionIds.insert(id) }
        }
        return hits
    }

    /// Deletes a session (its sentences and translations cascade) and its audio archive.
    func deleteSession(_ session: MeetingSession, audioDirectory: URL = AppPaths.sessions) throws {
        _ = try writer.write { try session.delete($0) }
        if let url = session.audioURL(in: audioDirectory) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func rename(sessionId: UUID, to title: String?) throws {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed?.isEmpty == false ? trimmed : nil
        try writer.write { db in
            try db.execute(sql: "UPDATE sessions SET title = ? WHERE id = ?", arguments: [value, sessionId.uuidString])
        }
    }

    /// Backs up the whole database into a standalone SQLite file (`VACUUM INTO`; does not affect an ongoing recording).
    /// An existing target file is deleted first (the save panel has already confirmed the overwrite).
    func backup(to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try writer.vacuum(into: url.path)
    }
}
