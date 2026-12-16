import Foundation
import GRDB

/// Which audio source a segment came from.
enum SegmentChannel: String, Codable, Sendable {
    /// System audio (the other party in a meeting).
    case remote
    /// Microphone (the user), recorded only when "Transcribe my microphone" is on.
    case me
}

extension SegmentChannel {
    /// Speaker label used in the notch, the meeting records window and exports.
    var speakerLabel: String {
        switch self {
        case .remote: String(localized: "Others", comment: "Speaker label: the other people in the meeting (system audio)")
        case .me: String(localized: "Me", comment: "Speaker label: the user (microphone)")
        }
    }
}

/// Segment version: live transcription, or a refined version re-transcribed by a large model after the meeting.
enum SegmentRevision: String, Codable, Sendable {
    case live
    case refined
}

/// Segment flags. Flagged sentences are not shown in the subtitles but are fully stored in the database.
struct SegmentFlags: OptionSet, Codable, Sendable, Hashable {
    let rawValue: Int

    /// Suspected Whisper hallucination (fixed phrases such as "Thank you" or "Bye" that are common in silence or music).
    static let possibleHallucination = SegmentFlags(rawValue: 1 << 0)
    /// Low confidence (high no-speech probability and low average log probability).
    static let lowConfidence = SegmentFlags(rawValue: 1 << 1)
    /// Excessive repetition (abnormal compression ratio, common when the model gets stuck in a loop).
    static let repetitive = SegmentFlags(rawValue: 1 << 2)
    /// A "me" sentence that repeats what the other side said at the same time: the microphone picked up the speakers.
    static let echo = SegmentFlags(rawValue: 1 << 3)
}

/// All UUIDs in the records are stored as uppercase strings, for easy inspection and joining directly in SQL.
protocol UppercaseUUIDRecord: EncodableRecord {}

extension UppercaseUUIDRecord {
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

/// One listening run (one meeting).
struct MeetingSession: Codable, Identifiable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "sessions"
    static let segments = hasMany(SegmentRecord.self)

    var id: UUID
    var startedAt: Date
    var endedAt: Date?
    var title: String?
    var sourceLanguage: String?
    var targetLanguage: String?
    /// Transcription engine, e.g. "whisper".
    var asrEngine: String
    /// Model name, e.g. a Whisper variant.
    var asrModel: String?
    /// File name of the audio archive (located in `AppPaths.sessions`; see `audioURL(in:)`).
    var audioPath: String?
    var notes: String?

    var segments: QueryInterfaceRequest<SegmentRecord> { request(for: Self.segments) }
}

/// One confirmed transcription sentence. Times are in milliseconds, measured from the audio at session start.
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

/// One translation of a sentence. A sentence can hold translations from several engines/models, for comparison.
struct TranslationRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "translations"
    static let segment = belongsTo(SegmentRecord.self)

    var segmentId: UUID
    /// Translation engine, e.g. "apple", "llm:<profile id>".
    var engine: String
    /// Model name; an empty string for Apple Translation.
    var model: String
    var targetLanguage: String
    var text: String
    /// Time taken from submitting the translation to getting the result.
    var latencyMs: Int?
    var createdAt: Date
}

extension MeetingSession {
    /// Location of the archived audio inside `directory`; `nil` when the session has no archive.
    func audioURL(in directory: URL) -> URL? {
        audioPath.map { directory.appendingPathComponent($0) }
    }
}
