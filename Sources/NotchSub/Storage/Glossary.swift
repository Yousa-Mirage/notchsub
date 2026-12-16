import Foundation
import GRDB

/// One glossary entry: a fixed translation.
struct GlossaryTerm: Codable, Identifiable, Sendable, Equatable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "glossary_terms"

    var id: UUID
    var source: String
    var target: String
    var note: String?
    var enabled: Bool
    var createdAt: Date

    init(id: UUID = UUID(), source: String, target: String, note: String? = nil, enabled: Bool = true, createdAt: Date = Date()) {
        self.id = id
        self.source = source
        self.target = target
        self.note = note
        self.enabled = enabled
        self.createdAt = createdAt
    }
}

extension AppDatabase {
    func glossary(enabledOnly: Bool = false) throws -> [GlossaryTerm] {
        try writer.read { db in
            var request = GlossaryTerm.order(Column("createdAt"))
            if enabledOnly { request = request.filter(Column("enabled") == true) }
            return try request.fetchAll(db)
        }
    }

    /// Replaces the whole glossary with the edited list. Rows with an empty source or target are dropped, and leading/trailing whitespace is trimmed.
    func replaceGlossary(with terms: [GlossaryTerm]) throws {
        try writer.write { db in
            try GlossaryTerm.deleteAll(db)
            for var term in terms {
                term.source = term.source.trimmingCharacters(in: .whitespacesAndNewlines)
                term.target = term.target.trimmingCharacters(in: .whitespacesAndNewlines)
                term.note = term.note?.trimmingCharacters(in: .whitespacesAndNewlines)
                if term.note?.isEmpty == true { term.note = nil }
                guard !term.source.isEmpty, !term.target.isEmpty else { continue }
                try term.insert(db)
            }
        }
    }
}
