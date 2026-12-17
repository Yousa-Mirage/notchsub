import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct MeetingHistoryModelTests {
    /// Waits up to two seconds for `condition`.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Gives observations a moment to deliver anything they (wrongly) would.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(150))
    }

    private func sentence(_ text: String, at start: Double) -> TranscriptSegment {
        TranscriptSegment(text: text, language: "en", start: start, end: start + 1)
    }

    @Test func observesOnlyWhileVisible() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: nil, asrEngine: "whisper", asrModel: nil, at: start)
        recorder.record(sentence("First meeting.", at: 0), at: start)
        recorder.end(at: start.addingTimeInterval(10))
        await recorder.flush()

        let model = MeetingHistoryModel(database: database) { nil }
        model.start()
        #expect(await eventually { model.sessions.count == 1 && model.lines.count == 1 })

        model.setVisible(false)
        #expect(!model.isObserving)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: nil, asrEngine: "whisper", asrModel: nil, at: start.addingTimeInterval(60))
        recorder.record(sentence("Second meeting.", at: 0), at: start.addingTimeInterval(60))
        await recorder.flush()
        await settle()
        #expect(model.sessions.count == 1)

        // Shown again, the window catches up with what happened meanwhile.
        model.setVisible(true)
        #expect(await eventually { model.sessions.count == 2 })
        recorder.end()
        await recorder.flush()
    }

    @Test func otherSessionsWritesDoNotRefetchTheSelectedTranscript() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil, at: start)
        let first = try #require(recorder.record(sentence("Old meeting.", at: 0), at: start))
        recorder.end(at: start.addingTimeInterval(10))
        await recorder.flush()
        let old = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })

        let model = MeetingHistoryModel(database: database) { nil }
        model.start()
        model.selection = old.id
        #expect(await eventually { model.lines.count == 1 })
        await settle()
        let fetches = model.transcriptFetchCount

        // A new meeting is recorded while the old one is shown.
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil, at: start.addingTimeInterval(60))
        for index in 0 ..< 5 {
            if let id = recorder.record(sentence("New sentence \(index).", at: Double(index))) {
                recorder.recordTranslation(segmentId: id, engine: "apple", targetLanguage: "zh-Hans", text: "新句子", latencyMs: nil)
            }
        }
        await recorder.flush()
        #expect(await eventually { model.sessions.first?.segmentCount == 5 })
        await settle()
        #expect(model.selection == old.id)
        #expect(model.transcriptFetchCount == fetches)

        // A late translation of the shown meeting still arrives.
        recorder.recordTranslation(segmentId: first, engine: "llm:local", targetLanguage: "zh-Hans", text: "旧会议。", latencyMs: nil)
        await recorder.flush()
        #expect(await eventually { model.lines.first?.translation?.text == "旧会议。" })
        #expect(model.transcriptFetchCount == fetches + 1)
        recorder.end()
        await recorder.flush()
    }

    @Test func fingerprintChangesWithEveryKindOfEdit() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil)
        let id = try #require(recorder.record(sentence("Hello.", at: 0)))
        await recorder.flush()
        let session = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })
        func fingerprint() async throws -> TranscriptFingerprint? {
            try await database.writer.read { try AppDatabase.transcriptFingerprint($0, sessionId: session.id) }
        }
        var seen = [try await fingerprint()]

        recorder.record(sentence("World.", at: 1))
        await recorder.flush()
        seen.append(try await fingerprint())
        recorder.recordTranslation(segmentId: id, engine: "apple", targetLanguage: "zh-Hans", text: "你好。", latencyMs: nil)
        await recorder.flush()
        seen.append(try await fingerprint())
        // Replacing a translation with a different text, even with the same timestamp.
        let date = Date()
        recorder.recordTranslation(segmentId: id, engine: "apple", targetLanguage: "zh-Hans", text: "您好。", latencyMs: nil, at: date)
        await recorder.flush()
        seen.append(try await fingerprint())
        recorder.recordTranslation(segmentId: id, engine: "apple", targetLanguage: "zh-Hans", text: "你好呀。", latencyMs: nil, at: date)
        await recorder.flush()
        seen.append(try await fingerprint())
        recorder.addFlags([.echo], to: id)
        await recorder.flush()
        seen.append(try await fingerprint())
        recorder.end()
        await recorder.flush()

        #expect(Set(seen.map { "\($0.map { [$0.rows, $0.translations, $0.flags, $0.textLength, $0.checksum] } ?? [])\($0?.latestTranslation ?? "")" }).count == seen.count)
    }
}
