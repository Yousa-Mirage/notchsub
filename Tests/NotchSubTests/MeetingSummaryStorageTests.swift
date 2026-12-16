import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct MeetingSummaryStorageTests {
    private func makeSession(_ database: AppDatabase) throws -> MeetingSession {
        let session = MeetingSession(
            id: UUID(), startedAt: Date(), endedAt: Date(), title: nil, sourceLanguage: "en", targetLanguage: "zh-Hans",
            asrEngine: "whisper", asrModel: nil, audioPath: nil, notes: nil
        )
        try database.writer.write { try session.insert($0) }
        return session
    }

    private func record(_ session: MeetingSession, at date: Date = Date()) -> MeetingSummaryRecord {
        MeetingSummaryRecord(
            id: UUID(), sessionId: session.id, createdAt: date, finishedAt: nil, status: .running, error: nil,
            profileId: UUID(), profileName: "Ollama", model: "qwen3", language: "zh-Hans",
            promptVersion: 1, chunkCount: nil, overview: nil, content: nil
        )
    }

    private let content = MeetingSummaryContent(
        keyPoints: [MeetingSummaryItem(text: "A", segmentIds: [UUID()], startMs: 1000)],
        decisions: [],
        actionItems: [MeetingSummaryItem(text: "B", owner: "Me", due: "Friday", segmentIds: [UUID(), UUID()], startMs: 0, approximate: true)]
    )

    @Test func migrationCreatesTheSummariesTable() throws {
        let database = try AppDatabase.inMemory()
        try database.writer.read { db in
            #expect(try db.tableExists("summaries"))
            let columns = try db.columns(in: "summaries").map(\.name)
            for column in ["sessionId", "status", "error", "profileId", "model", "language", "promptVersion", "overview", "content"] {
                #expect(columns.contains(column))
            }
        }
        let applied = try database.writer.read { try AppDatabase.migrator.appliedIdentifiers($0) }
        #expect(applied.contains("v4"))
    }

    @Test func finishingStoresTheContentAndReplacesOlderSummaries() async throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let first = record(session, at: Date(timeIntervalSince1970: 100))
        try await database.beginSummary(first)
        try await database.finishSummary(id: first.id, sessionId: session.id, overview: "Old", content: MeetingSummaryContent(), chunkCount: 1)
        let second = record(session, at: Date(timeIntervalSince1970: 200))
        try await database.beginSummary(second)

        // While regenerating, the old summary is still shown.
        var state = try await database.writer.read { try AppDatabase.summaryState($0, sessionId: session.id) }
        #expect(state.latest?.id == second.id)
        #expect(state.latest?.status == .running)
        #expect(state.done?.overview == "Old")

        try await database.finishSummary(id: second.id, sessionId: session.id, overview: "New", content: content, chunkCount: 2)
        state = try await database.writer.read { try AppDatabase.summaryState($0, sessionId: session.id) }
        #expect(state.latest == state.done)
        #expect(state.done?.overview == "New")
        #expect(state.done?.content == content)
        #expect(state.done?.chunkCount == 2)
        #expect(state.done?.finishedAt != nil)
        let count = try await database.writer.read { try MeetingSummaryRecord.fetchCount($0) }
        #expect(count == 1)
    }

    @Test func aFailedRegenerateKeepsThePreviousSummary() async throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        let first = record(session, at: Date(timeIntervalSince1970: 100))
        try await database.beginSummary(first)
        try await database.finishSummary(id: first.id, sessionId: session.id, overview: "Good", content: content, chunkCount: 1)
        let second = record(session, at: Date(timeIntervalSince1970: 200))
        try await database.beginSummary(second)
        try await database.failSummary(id: second.id, error: "HTTP 500")
        var state = try await database.writer.read { try AppDatabase.summaryState($0, sessionId: session.id) }
        #expect(state.latest?.status == .failed)
        #expect(state.latest?.error == "HTTP 500")
        #expect(state.done?.overview == "Good")
        // The next attempt drops the failed one.
        try await database.beginSummary(record(session, at: Date(timeIntervalSince1970: 300)))
        let statuses = try await database.writer.read { try MeetingSummaryRecord.order(Column("createdAt")).fetchAll($0).map(\.status) }
        #expect(statuses == [.done, .running])
        state = try await database.writer.read { try AppDatabase.summaryState($0, sessionId: session.id) }
        #expect(state.done?.overview == "Good")
    }

    @Test func runsCutOffByQuittingAreMarkedFailed() async throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        try await database.beginSummary(record(session))
        try database.interruptRunningSummaries()
        let state = try await database.writer.read { try AppDatabase.summaryState($0, sessionId: session.id) }
        #expect(state.latest?.status == .failed)
        #expect(state.latest?.error?.isEmpty == false)
        #expect(state.done == nil)
    }

    @Test func deletingTheSessionDeletesItsSummaries() async throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(database)
        try await database.beginSummary(record(session))
        try database.deleteSession(session)
        let count = try await database.writer.read { try MeetingSummaryRecord.fetchCount($0) }
        #expect(count == 0)
    }
}
