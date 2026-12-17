import Foundation
import GRDB
import os

/// Records one listening run as a session: session start/end, per-sentence source text, translations, and (optionally) an audio archive.
///
/// All writes are queued on the database's serial write queue via `asyncWrite`, run in call order, and do not block the caller
/// (guaranteeing a sentence is written before its translation). Can be called from any thread.
final class MeetingRecorder: @unchecked Sendable {
    private let database: AppDatabase
    private let lock = NSLock()
    private var session: MeetingSession?
    /// Absolute buffer time (seconds) at session start; subtracting it from a segment's time gives the time relative to the session start.
    private var originSeconds: TimeInterval = 0
    private var segmentCount = 0
    private var audio: SessionAudioWriter?
    /// Audio archive of the most recently ended session (`flush()` waits for it to finish writing).
    private var closingAudio: SessionAudioWriter?
    /// Audio archive directory; `MeetingSession.audioPath` stores a file name inside this directory.
    let audioDirectory: URL
    private let logger = Logger(category: "storage")

    /// Called when a write fails (on the database write queue).
    var onError: (@Sendable (String) -> Void)?

    init(database: AppDatabase, audioDirectory: URL = AppPaths.sessions) {
        self.database = database
        self.audioDirectory = audioDirectory
    }

    var currentSession: MeetingSession? { lock.withLock { session } }

    /// Starts a new session; does nothing if a session is already active.
    func begin(
        originSeconds: TimeInterval,
        sourceLanguage: String?,
        targetLanguage: String?,
        asrEngine: String,
        asrModel: String?,
        archiveAudio: Bool = false,
        at date: Date = Date()
    ) {
        let new: MeetingSession? = lock.withLock {
            guard session == nil else { return nil }
            let id = UUID()
            var writer: SessionAudioWriter?
            if archiveAudio {
                let url = audioDirectory.appendingPathComponent("\(id.uuidString).\(SessionAudioWriter.fileExtension)")
                do {
                    writer = try SessionAudioWriter(url: url)
                    writer?.onError = onError
                } catch {
                    logger.error("Couldn’t create the audio archive: \(error.localizedDescription, privacy: .public)")
                    onError?(String(localized: "Couldn’t create the audio archive: \(error.localizedDescription)"))
                }
            }
            let created = MeetingSession(
                id: id, startedAt: date, endedAt: nil, title: nil,
                sourceLanguage: sourceLanguage, targetLanguage: targetLanguage,
                asrEngine: asrEngine, asrModel: asrModel,
                audioPath: writer?.url.lastPathComponent, notes: nil
            )
            session = created
            audio = writer
            self.originSeconds = originSeconds
            segmentCount = 0
            return created
        }
        guard let new else { return }
        write(String(localized: "Couldn’t save the new meeting")) { try new.insert($0) }
    }

    /// Appends session audio (16 kHz mono). It must match the samples fed to the transcription buffer exactly,
    /// so a sentence's `startMs`/`endMs` is its position in the archived audio.
    func appendAudio(_ samples: [Float]) {
        lock.withLock { audio }?.append(samples)
    }

    /// Ends the current session. A session without any sentences is deleted outright, so empty sessions do not appear in the records.
    func end(at date: Date = Date()) {
        let finished: (MeetingSession, Int, SessionAudioWriter?)? = lock.withLock {
            guard let current = session else { return nil }
            session = nil
            defer {
                closingAudio = audio
                audio = nil
            }
            return (current, segmentCount, audio)
        }
        guard let (current, count, writer) = finished else { return }
        if let writer {
            let url = writer.url
            writer.close {
                if count == 0 { try? FileManager.default.removeItem(at: url) }
            }
        }
        write(String(localized: "Couldn’t finish saving the meeting")) { db in
            if count == 0 {
                _ = try current.delete(db)
            } else {
                var ended = current
                ended.endedAt = date
                try ended.update(db, columns: ["endedAt"])
            }
        }
    }

    /// Records one confirmed transcription sentence. Returns `nil` when there is no active session.
    @discardableResult
    func record(
        _ segment: TranscriptSegment,
        id: UUID = UUID(),
        channel: SegmentChannel = .remote,
        at date: Date = Date()
    ) -> UUID? {
        let record: SegmentRecord? = lock.withLock {
            guard let current = session else { return nil }
            segmentCount += 1
            return SegmentRecord(
                id: id,
                sessionId: current.id,
                channel: channel,
                startMs: Self.milliseconds(segment.start - originSeconds),
                endMs: Self.milliseconds(segment.end - originSeconds),
                original: segment.text,
                language: segment.language,
                flags: segment.flags,
                revision: .live,
                createdAt: date
            )
        }
        guard let record else { return nil }
        write(String(localized: "Couldn’t save a sentence")) { try record.insert($0) }
        return record.id
    }

    /// Adds flags to a sentence that was already recorded (e.g. a "me" sentence found to be an echo after the other side's matching sentence arrived).
    func addFlags(_ flags: SegmentFlags, to segmentId: UUID) {
        write(String(localized: "Couldn’t save a sentence")) { db in
            try db.execute(
                sql: "UPDATE segments SET flags = flags | ? WHERE id = ?",
                arguments: [flags.rawValue, segmentId.uuidString]
            )
        }
    }

    /// Records (or replaces) the translation of a sentence.
    func recordTranslation(
        segmentId: UUID,
        engine: String,
        model: String = "",
        targetLanguage: String,
        text: String,
        latencyMs: Int?,
        at date: Date = Date()
    ) {
        let translation = TranslationRecord(
            segmentId: segmentId, engine: engine, model: model, targetLanguage: targetLanguage,
            text: text, latencyMs: latencyMs, createdAt: date
        )
        write(String(localized: "Couldn’t save a translation")) { try translation.upsert($0) }
    }

    /// Waits until all previously queued database writes and the audio archives of ended sessions have finished.
    func flush() async {
        _ = try? await database.writer.write { _ in }
        await lock.withLock { closingAudio }?.finish()
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        max(0, Int((seconds * 1000).rounded()))
    }

    private func write(_ what: String, _ updates: @escaping @Sendable (Database) throws -> Void) {
        let logger = logger
        let onError = onError
        database.writer.asyncWrite(updates) { _, result in
            if case let .failure(error) = result {
                logger.error("\(what, privacy: .public): \(error.localizedDescription, privacy: .public)")
                onError?("\(what): \(error.localizedDescription)")
            }
        }
    }
}

extension AppDatabase {
    /// Whether any meeting has been recorded.
    func hasSessions() throws -> Bool {
        try writer.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sessions)") ?? false }
    }

    /// Sessions left unfinished by the last abnormal exit: the end time is set to the last sentence's time; sessions without sentences are deleted along with their audio archive.
    /// (An ADTS audio archive stays playable after an abnormal exit, so sessions with sentences keep their audio.)
    func closeUnfinishedSessions(audioDirectory: URL = AppPaths.sessions) throws {
        let orphanAudio = try writer.write { db -> [String] in
            let empty = "endedAt IS NULL AND NOT EXISTS (SELECT 1 FROM segments WHERE sessionId = sessions.id)"
            let audio = try String.fetchAll(db, sql: "SELECT audioPath FROM sessions WHERE audioPath IS NOT NULL AND \(empty)")
            try db.execute(sql: "DELETE FROM sessions WHERE \(empty)")
            try db.execute(sql: """
                UPDATE sessions
                SET endedAt = (SELECT max(createdAt) FROM segments WHERE sessionId = sessions.id)
                WHERE endedAt IS NULL
                """)
            return audio
        }
        for name in orphanAudio {
            try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(name))
        }
    }
}
