import Foundation
import GRDB

/// 片段来自哪一路声音。
enum SegmentChannel: String, Codable, Sendable {
    /// 系统声音（会议里的对方）。
    case remote
    /// 麦克风（自己），阶段 7 使用。
    case me
}

/// 片段版本：实时转写，或会后用大模型重新转写的精修版。
enum SegmentRevision: String, Codable, Sendable {
    case live
    case refined
}

/// 片段标记。被标记的句子不在字幕里显示，但完整保存在数据库里。
struct SegmentFlags: OptionSet, Codable, Sendable, Hashable {
    let rawValue: Int

    /// 疑似 Whisper 幻觉（"Thank you"、"Bye" 等在静音或音乐里常见的固定句）。
    static let possibleHallucination = SegmentFlags(rawValue: 1 << 0)
    /// 置信度低（no-speech 概率高且平均对数概率低）。
    static let lowConfidence = SegmentFlags(rawValue: 1 << 1)
    /// 重复度过高（压缩比异常，常见于模型卡在循环里）。
    static let repetitive = SegmentFlags(rawValue: 1 << 2)
}

/// 所有记录里的 UUID 都按大写字符串存储，便于直接用 SQL 查看和关联。
protocol UppercaseUUIDRecord: EncodableRecord {}

extension UppercaseUUIDRecord {
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

/// 一次收听（一场会议）。
struct MeetingSession: Codable, Identifiable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "sessions"
    static let segments = hasMany(SegmentRecord.self)

    var id: UUID
    var startedAt: Date
    var endedAt: Date?
    var title: String?
    var sourceLanguage: String?
    var targetLanguage: String?
    /// 转写引擎，例如 "whisper"。
    var asrEngine: String
    /// 模型名，例如 Whisper 变体。
    var asrModel: String?
    /// 音频存档的文件名（位于 `AppPaths.sessions`，见 `MeetingRecorder.audioURL(for:)`）。
    var audioPath: String?
    var notes: String?

    var segments: QueryInterfaceRequest<SegmentRecord> { request(for: Self.segments) }
}

/// 一句已确认的转写。时间以毫秒计，从会话开始时的音频起算。
struct SegmentRecord: Codable, Identifiable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "segments"
    static let session = belongsTo(MeetingSession.self)
    static let translations = hasMany(TranslationRecord.self)

    var id: UUID
    var sessionId: UUID
    var channel: SegmentChannel
    var startMs: Int
    var endMs: Int
    var original: String
    var language: String?
    var flags: SegmentFlags
    var revision: SegmentRevision
    var createdAt: Date
}

/// 一句话的一份译文。同一句可以保存多个引擎/模型的译文，方便对比。
struct TranslationRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "translations"
    static let segment = belongsTo(SegmentRecord.self)

    var segmentId: UUID
    /// 翻译引擎，例如 "apple"、"llm:<配置 id>"。
    var engine: String
    /// 模型名；Apple 翻译为空字符串。
    var model: String
    var targetLanguage: String
    var text: String
    /// 从提交翻译到拿到结果的耗时。
    var latencyMs: Int?
    var createdAt: Date
}
