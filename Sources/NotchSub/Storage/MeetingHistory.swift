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

/// Exports a meeting record as Markdown or SRT subtitles. Flagged sentences (suspected hallucinations, echo, etc.) are not exported by default.
/// When the meeting has microphone ("me") sentences, every sentence is labelled with its speaker.
enum TranscriptExporter {
    static func markdown(
        session: MeetingSession,
        lines: [TranscriptLine],
        summary: MeetingSummaryRecord? = nil,
        includeFlagged: Bool = false,
        timeZone: TimeZone = .current
    ) -> String {
        var output = "# \(title(of: session, timeZone: timeZone))\n\n"
        var meta: [String] = ["- \(dateText(session.startedAt, timeZone: timeZone))"]
        if let ended = session.endedAt {
            meta.append("- \(clock(Int(ended.timeIntervalSince(session.startedAt) * 1000), withHours: true))")
        }
        let languages = [session.sourceLanguage, session.targetLanguage].compactMap { $0 }
        if !languages.isEmpty { meta.append("- \(languages.joined(separator: " → "))") }
        meta.append("- \([session.asrEngine, session.asrModel].compactMap { $0 }.joined(separator: " / "))")
        output += meta.joined(separator: "\n") + "\n\n"
        if let summary {
            // The transcript gets its own heading after the summary.
            output += summaryMarkdown(summary) + "## \(String(localized: "Transcript"))\n\n"
        }
        let lines = exported(lines, includeFlagged: includeFlagged)
        let labelled = hasSpeakers(lines)
        for line in lines {
            let speaker = labelled ? " \(line.segment.channel.speakerLabel):" : ""
            output += "**[\(clock(line.segment.startMs, withHours: false))]\(speaker)** \(line.segment.original)\n"
            if let translation = line.translation?.text, !translation.isEmpty {
                output += "> \(translation)\n"
            }
            output += "\n"
        }
        return output
    }

    static func srt(lines: [TranscriptLine], includeTranslation: Bool = true, includeFlagged: Bool = false) -> String {
        var output = ""
        let lines = exported(lines, includeFlagged: includeFlagged)
        let labelled = hasSpeakers(lines)
        for (index, line) in lines.enumerated() {
            let end = max(line.segment.endMs, line.segment.startMs + 1)
            output += "\(index + 1)\n"
            output += "\(srtTime(line.segment.startMs)) --> \(srtTime(end))\n"
            output += (labelled ? "\(line.segment.channel.speakerLabel): " : "") + line.segment.original + "\n"
            if includeTranslation, let translation = line.translation?.text, !translation.isEmpty {
                output += translation + "\n"
            }
            output += "\n"
        }
        return output
    }

    static func title(of session: MeetingSession, timeZone: TimeZone = .current) -> String {
        if let title = session.title, !title.isEmpty { return title }
        return dateText(session.startedAt, timeZone: timeZone)
    }

    /// A default name suitable for a file name, for example `2026-12-17 14-05`.
    static func fileName(for session: MeetingSession, timeZone: TimeZone = .current) -> String {
        if let title = session.title, !title.isEmpty {
            return title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        return formatter.string(from: session.startedAt)
    }

    /// `mm:ss`, or `h:mm:ss` beyond one hour or when `withHours` is set.
    static func clock(_ milliseconds: Int, withHours: Bool) -> String {
        let total = max(0, milliseconds) / 1000
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        if withHours || h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    static func srtTime(_ milliseconds: Int) -> String {
        let ms = max(0, milliseconds)
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// Whether the lines include the user's own ("me") sentences, so speakers need telling apart.
    static func hasSpeakers(_ lines: [TranscriptLine]) -> Bool {
        lines.contains { $0.segment.channel == .me }
    }

    private static func exported(_ lines: [TranscriptLine], includeFlagged: Bool) -> [TranscriptLine] {
        includeFlagged ? lines : lines.filter { $0.segment.flags.isEmpty }
    }

    private static func dateText(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
