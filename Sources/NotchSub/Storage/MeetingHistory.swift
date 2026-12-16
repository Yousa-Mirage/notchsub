import Foundation
import GRDB

/// 会议列表的一行：会话本身 + 句子数 + 第一句（预览用）。
struct SessionSummary: Identifiable, Equatable, Sendable, FetchableRecord {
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

/// 会议记录里的一句：原文 + 最新的一份译文。
struct TranscriptLine: Identifiable, Equatable, Sendable {
    var segment: SegmentRecord
    var translation: TranslationRecord?

    var id: UUID { segment.id }
}

/// 检索结果：命中的会话和句子。
struct SearchHits: Equatable, Sendable {
    var sessionIds: Set<UUID> = []
    var segmentIds: Set<UUID> = []
}

extension AppDatabase {
    /// 所有会话，新的在前。`only` 不为 `nil` 时只返回其中的会话。
    static func sessionSummaries(_ db: Database, only ids: Set<UUID>? = nil) throws -> [SessionSummary] {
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
        return try SessionSummary.fetchAll(db, sql: sql, arguments: arguments)
    }

    /// 一场会议的全部句子（按时间），每句带最新的一份译文。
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

    /// 在原文和译文里检索。不少于 3 个字符用 FTS5（trigram），更短的用 LIKE。
    /// 空检索词返回 `nil`（不过滤）。
    static func search(_ db: Database, _ query: String) throws -> SearchHits? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        let rows: [Row]
        if term.unicodeScalars.count >= 3 {
            // 整个检索词作为一个 FTS5 字符串（双引号内的双引号要写两遍），按子串匹配。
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

    /// 删除会话（句子、译文级联删除）及其音频存档。
    func deleteSession(_ session: MeetingSession, audioDirectory: URL = AppPaths.sessions) throws {
        _ = try writer.write { try session.delete($0) }
        if let name = session.audioPath {
            try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(name))
        }
    }

    func rename(sessionId: UUID, to title: String?) throws {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed?.isEmpty == false ? trimmed : nil
        try writer.write { db in
            try db.execute(sql: "UPDATE sessions SET title = ? WHERE id = ?", arguments: [value, sessionId.uuidString])
        }
    }

    /// 把整个数据库备份成一个独立的 SQLite 文件（`VACUUM INTO`，不影响正在进行的记录）。
    /// 目标文件已存在时先删除（保存面板已经确认过覆盖）。
    func backup(to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try writer.vacuum(into: url.path)
    }
}

/// 把会议记录导出成 Markdown 或 SRT 字幕。被标记的句子（疑似幻觉等）默认不导出。
enum TranscriptExporter {
    static func markdown(
        session: MeetingSession,
        lines: [TranscriptLine],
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
        for line in exported(lines, includeFlagged: includeFlagged) {
            output += "**[\(clock(line.segment.startMs, withHours: false))]** \(line.segment.original)\n"
            if let translation = line.translation?.text, !translation.isEmpty {
                output += "> \(translation)\n"
            }
            output += "\n"
        }
        return output
    }

    static func srt(lines: [TranscriptLine], includeTranslation: Bool = true, includeFlagged: Bool = false) -> String {
        var output = ""
        for (index, line) in exported(lines, includeFlagged: includeFlagged).enumerated() {
            let end = max(line.segment.endMs, line.segment.startMs + 1)
            output += "\(index + 1)\n"
            output += "\(srtTime(line.segment.startMs)) --> \(srtTime(end))\n"
            output += line.segment.original + "\n"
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

    /// 适合做文件名的默认名称，例如 `2026-12-17 14-05`。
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

    /// `mm:ss`，超过一小时或 `withHours` 时为 `h:mm:ss`。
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
