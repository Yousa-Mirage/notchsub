import Foundation
import GRDB

/// Status of one summary run.
enum MeetingSummaryStatus: String, Codable, Sendable {
    case running
    /// Finished; `overview` and `content` hold the result.
    case done
    /// Failed, cancelled or interrupted by quitting; `error` says why. It can be run again.
    case failed
}

/// One summarised point. `segmentIds` are the sentences it was drawn from, `startMs` the first of them, so the
/// meeting records window can jump to the sentence and play the audio from there.
struct MeetingSummaryItem: Codable, Sendable, Equatable, Hashable {
    var text: String
    /// Action items only: who is responsible and by when, as the meeting said it (free text).
    var owner: String?
    var due: String?
    var segmentIds: [UUID]
    var startMs: Int?
    /// The model cited no valid sentence, so the reference points at the start of the part it came from.
    var approximate = false
}

/// The structured part of a summary, stored as one JSON column.
struct MeetingSummaryContent: Codable, Sendable, Equatable {
    var keyPoints: [MeetingSummaryItem] = []
    var decisions: [MeetingSummaryItem] = []
    var actionItems: [MeetingSummaryItem] = []

    var isEmpty: Bool { keyPoints.isEmpty && decisions.isEmpty && actionItems.isEmpty }
}

/// A post-meeting summary (table `summaries`, migration v4).
///
/// Every run inserts a row with status `running`. When a run succeeds, the session's other rows are deleted, so a
/// session keeps one finished summary; a failed or cancelled regenerate keeps the previous good one next to the
/// failed attempt (see `AppDatabase.beginSummary`).
struct MeetingSummaryRecord: Codable, Identifiable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "summaries"
    static let session = belongsTo(MeetingSession.self)

    var id: UUID
    var sessionId: UUID
    var createdAt: Date
    var finishedAt: Date?
    var status: MeetingSummaryStatus
    var error: String?
    /// The LLM profile that wrote it (`nil` once that profile is deleted is fine: the name is kept).
    var profileId: UUID?
    var profileName: String
    var model: String
    /// Language code the summary is written in (the target language at the time).
    var language: String
    /// `SummaryPrompt.version` used, so old summaries can be told apart after the prompt changes.
    var promptVersion: Int
    var chunkCount: Int?
    var overview: String?
    var content: MeetingSummaryContent?
}

/// What the meeting records window shows for one session: the latest attempt (running, failed or done) and the
/// latest finished summary (the same row when the latest attempt succeeded).
struct MeetingSummaryState: Equatable, Sendable {
    var latest: MeetingSummaryRecord?
    var done: MeetingSummaryRecord?
}

extension AppDatabase {
    static func summaryState(_ db: Database, sessionId: UUID) throws -> MeetingSummaryState {
        let all = MeetingSummaryRecord.filter(Column("sessionId") == sessionId.uuidString)
        return MeetingSummaryState(
            latest: try all.order(Column("createdAt").desc).fetchOne(db),
            done: try all.filter(Column("status") == MeetingSummaryStatus.done.rawValue).order(Column("createdAt").desc).fetchOne(db)
        )
    }

    /// The finished summary of a session, if any (for export).
    static func finishedSummary(_ db: Database, sessionId: UUID) throws -> MeetingSummaryRecord? {
        try summaryState(db, sessionId: sessionId).done
    }

    /// Inserts a `running` record for a new attempt. Earlier failed attempts of the session are dropped; the last
    /// finished summary stays until this attempt succeeds.
    func beginSummary(_ record: MeetingSummaryRecord) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM summaries WHERE sessionId = ? AND status != ?",
                arguments: [record.sessionId.uuidString, MeetingSummaryStatus.done.rawValue]
            )
            try record.insert(db)
        }
    }

    /// Stores a finished summary and deletes the session's other summaries (regenerating replaces).
    func finishSummary(id: UUID, sessionId: UUID, overview: String, content: MeetingSummaryContent, chunkCount: Int, at date: Date = Date()) async throws {
        try await writer.write { db in
            guard var record = try MeetingSummaryRecord.fetchOne(db, key: id.uuidString) else { return }
            record.status = .done
            record.error = nil
            record.overview = overview
            record.content = content
            record.chunkCount = chunkCount
            record.finishedAt = date
            try record.update(db)
            try db.execute(
                sql: "DELETE FROM summaries WHERE sessionId = ? AND id != ?",
                arguments: [sessionId.uuidString, id.uuidString]
            )
        }
    }

    func failSummary(id: UUID, error message: String, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE summaries SET status = ?, error = ?, finishedAt = ? WHERE id = ?",
                arguments: [MeetingSummaryStatus.failed.rawValue, message, date, id.uuidString]
            )
        }
    }

    /// Summaries still `running` at launch were cut off when the app last quit: mark them failed so they can be run again.
    func interruptRunningSummaries(at date: Date = Date()) throws {
        let message = String(localized: "Interrupted because NotchSub quit. Generate it again.")
        try writer.write { db in
            try db.execute(
                sql: "UPDATE summaries SET status = ?, error = ?, finishedAt = ? WHERE status = ?",
                arguments: [MeetingSummaryStatus.failed.rawValue, message, date, MeetingSummaryStatus.running.rawValue]
            )
        }
    }
}
