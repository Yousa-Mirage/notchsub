import Foundation
import GRDB
import os

/// 把一次收听记录成一个会话：会话开始/结束、逐句原文、译文，以及（可选）音频存档。
///
/// 所有写入都通过 `asyncWrite` 排进数据库的串行写队列，按调用顺序执行，不阻塞调用方
/// （保证"先写句子、后写它的译文"）。可以在任意线程调用。
final class MeetingRecorder: @unchecked Sendable {
    private let database: AppDatabase
    private let lock = NSLock()
    private var session: MeetingSession?
    /// 会话开始时缓冲区的绝对时间（秒）；片段时间减去它，就是相对会话开头的时间。
    private var originSeconds: TimeInterval = 0
    private var segmentCount = 0
    private var audio: SessionAudioWriter?
    /// 最近一次结束的会话的音频存档（`flush()` 等它写完）。
    private var closingAudio: SessionAudioWriter?
    /// 音频存档目录；`MeetingSession.audioPath` 存的是这个目录下的文件名。
    let audioDirectory: URL
    private let logger = Logger(subsystem: "com.notchsub.app", category: "storage")

    /// 写入失败时调用（在数据库写队列上）。
    var onError: (@Sendable (String) -> Void)?

    init(database: AppDatabase, audioDirectory: URL = AppPaths.sessions) {
        self.database = database
        self.audioDirectory = audioDirectory
    }

    var currentSession: MeetingSession? { lock.withLock { session } }

    /// 开始一个新会话；已有会话时什么都不做。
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
                    logger.error("创建音频存档失败：\(error.localizedDescription, privacy: .public)")
                    onError?("创建音频存档失败：\(error.localizedDescription)")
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
        write("创建会话") { try new.insert($0) }
    }

    /// 追加会话音频（16 kHz 单声道）。应与送进转写缓冲区的样本完全一致，
    /// 这样句子的 `startMs`/`endMs` 就是它在存档音频里的位置。
    func appendAudio(_ samples: [Float]) {
        lock.withLock { audio }?.append(samples)
    }

    /// 结束当前会话。没有任何句子的会话直接删除，避免记录里出现空会话。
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
        write("结束会话") { db in
            if count == 0 {
                _ = try current.delete(db)
            } else {
                var ended = current
                ended.endedAt = date
                try ended.update(db, columns: ["endedAt"])
            }
        }
    }

    /// 记录一句已确认的转写。没有进行中的会话时返回 `nil`。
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
        write("写入句子") { try record.insert($0) }
        return record.id
    }

    /// 记录（或替换）一句话的译文。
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
        write("写入译文") { try translation.upsert($0) }
    }

    /// 等待此前排队的数据库写入和已结束会话的音频存档全部完成。
    func flush() async {
        _ = try? await database.writer.write { _ in }
        await lock.withLock { closingAudio }?.finish()
    }

    /// 存档音频的位置；会话没有存档时为 `nil`。
    func audioURL(for session: MeetingSession) -> URL? {
        session.audioPath.map { audioDirectory.appendingPathComponent($0) }
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        max(0, Int((seconds * 1000).rounded()))
    }

    private func write(_ what: String, _ updates: @escaping @Sendable (Database) throws -> Void) {
        let logger = logger
        let onError = onError
        database.writer.asyncWrite(updates) { _, result in
            if case let .failure(error) = result {
                logger.error("\(what, privacy: .public)失败：\(error.localizedDescription, privacy: .public)")
                onError?("\(what)失败：\(error.localizedDescription)")
            }
        }
    }
}

extension AppDatabase {
    /// 上次异常退出时没结束的会话：结束时间设为最后一句的时间；没有句子的连同音频存档直接删除。
    /// （ADTS 音频存档在异常退出后仍可播放，所以有句子的会话保留音频。）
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
