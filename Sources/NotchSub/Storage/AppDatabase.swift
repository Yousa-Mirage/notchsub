import Foundation
import GRDB

/// 会议记录数据库（SQLite + GRDB）。
///
/// 磁盘上用 `DatabasePool`（WAL 模式）：转写线程逐句写入的同时，记录窗口可以读取，互不阻塞。
/// 测试使用内存数据库。表结构通过 `migrator` 按版本迁移，后续阶段只追加新的迁移。
final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// 打开（必要时创建）磁盘上的数据库。
    static func openOnDisk(at url: URL = AppPaths.database) throws -> AppDatabase {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        return try AppDatabase(DatabasePool(path: url.path))
    }

    static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue())
    }

    /// 全文检索用 trigram 分词器：能按子串搜索中文、日文等不用空格分词的语言。
    /// 注意 trigram 只能匹配不少于 3 个字符的检索词，更短的检索词要改用 LIKE。
    static let trigram = FTS5TokenizerDescriptor(components: ["trigram"])

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "sessions") { t in
                t.primaryKey("id", .text)
                t.column("startedAt", .datetime).notNull()
                t.column("endedAt", .datetime)
                t.column("title", .text)
                t.column("sourceLanguage", .text)
                t.column("targetLanguage", .text)
                t.column("asrEngine", .text).notNull()
                t.column("asrModel", .text)
                t.column("audioPath", .text)
                t.column("notes", .text)
            }
            try db.create(index: "sessions_on_startedAt", on: "sessions", columns: ["startedAt"])

            try db.create(table: "segments") { t in
                t.primaryKey("id", .text)
                t.belongsTo("session", inTable: "sessions", onDelete: .cascade).notNull()
                t.column("channel", .text).notNull().check { ["remote", "me"].contains($0) }
                t.column("startMs", .integer).notNull()
                t.column("endMs", .integer).notNull()
                t.column("original", .text).notNull()
                t.column("language", .text)
                t.column("flags", .integer).notNull().defaults(to: 0)
                t.column("revision", .text).notNull().defaults(to: "live")
                    .check { ["live", "refined"].contains($0) }
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "segments_on_session_start", on: "segments", columns: ["sessionId", "startMs"])

            try db.create(table: "translations") { t in
                t.belongsTo("segment", inTable: "segments", onDelete: .cascade).notNull()
                t.column("engine", .text).notNull()
                t.column("model", .text).notNull().defaults(to: "")
                t.column("targetLanguage", .text).notNull()
                t.column("text", .text).notNull()
                t.column("latencyMs", .integer)
                t.column("createdAt", .datetime).notNull()
                t.primaryKey(["segmentId", "engine", "model"])
            }

            // 外部内容全文索引，由 GRDB 生成的触发器与原表保持同步。
            try db.create(virtualTable: "segments_fts", using: FTS5()) { t in
                t.synchronize(withTable: "segments")
                t.tokenizer = trigram
                t.column("original")
            }
            try db.create(virtualTable: "translations_fts", using: FTS5()) { t in
                t.synchronize(withTable: "translations")
                t.tokenizer = trigram
                t.column("text")
            }
        }

        // 阶段 3：LLM 配置。密钥不在这里，存在钥匙串（见 `KeychainSecretStore`）。
        migrator.registerMigration("v2") { db in
            try db.create(table: "llm_profiles") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull()
                    .check { ["openAICompatible", "anthropic", "appleOnDevice"].contains($0) }
                t.column("baseURL", .text)
                t.column("model", .text).notNull()
                t.column("headers", .text).notNull().defaults(to: "{}")
                t.column("timeoutSeconds", .double).notNull().defaults(to: 30)
                t.column("maxConcurrency", .integer).notNull().defaults(to: 2)
                t.column("isLocalOverride", .boolean)
                t.column("effort", .text)
                t.column("serverSideFallback", .boolean).notNull().defaults(to: false)
                t.column("createdAt", .datetime).notNull()
            }
        }

        // 术语表：固定译法，注入 LLM 翻译提示词。
        migrator.registerMigration("v3") { db in
            try db.create(table: "glossary_terms") { t in
                t.primaryKey("id", .text)
                t.column("source", .text).notNull()
                t.column("target", .text).notNull()
                t.column("note", .text)
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("createdAt", .datetime).notNull()
            }
        }

        return migrator
    }
}

/// 应用数据目录。与 Whisper 模型目录相同：`~/Library/Application Support/NotchSub/`。
enum AppPaths {
    /// 数据库和音频存档所在目录。开发时可用环境变量 `NOTCHSUB_DATA_DIR` 指到别处
    /// （只影响会议记录，模型仍在原处），避免测试数据混进真实记录。
    static var support: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCHSUB_DATA_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return WhisperEngine.modelsBase
    }
    static var database: URL { support.appendingPathComponent("notchsub.sqlite") }
    /// 会话音频存档目录。
    static var sessions: URL { support.appendingPathComponent("sessions", isDirectory: true) }
}
