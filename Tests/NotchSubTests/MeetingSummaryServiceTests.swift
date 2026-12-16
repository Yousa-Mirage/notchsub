import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct MeetingSummaryServiceTests {
    private func scratchSettings() -> AppSettings {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return AppSettings(defaults: defaults)
    }

    private func profile(_ name: String) -> LLMProfile {
        var profile = LLMPreset.all.first { $0.id == "ollama" }!.makeProfile()
        profile.name = name
        profile.model = "qwen3"
        return profile
    }

    @Test func settingsDefaultToAutomaticAndOff() {
        let settings = scratchSettings()
        #expect(settings.summaryProfile == AppSettings.automaticSummaryProfile)
        #expect(!settings.autoSummarize)
    }

    @Test func resolvesTheSummaryProfile() {
        let (a, b) = (profile("A"), profile("B"))
        let resolve = MeetingSummaryService.resolveProfile
        #expect(resolve(AppSettings.automaticSummaryProfile, nil, []) == nil)
        #expect(resolve(AppSettings.automaticSummaryProfile, nil, [a, b]) == a)
        #expect(resolve(AppSettings.automaticSummaryProfile, b.id, [a, b]) == b)
        #expect(resolve(a.id.uuidString, b.id, [a, b]) == a)
        #expect(resolve(AppSettings.noSummaryProfile, b.id, [a, b]) == nil)
        // A chosen profile that was deleted falls back to automatic.
        #expect(resolve(UUID().uuidString, nil, [b]) == b)
    }

    @Test func autoRunGate() {
        let a = profile("A")
        let enough = SummaryPrompt.minimumSentencesForAutoRun
        #expect(MeetingSummaryService.autoRunDecision(enabled: false, profile: a, usableSentences: 100) == .disabled)
        #expect(MeetingSummaryService.autoRunDecision(enabled: true, profile: nil, usableSentences: 100) == .noProfile)
        #expect(MeetingSummaryService.autoRunDecision(enabled: true, profile: a, usableSentences: enough - 1) == .tooShort(sentences: enough - 1))
        #expect(MeetingSummaryService.autoRunDecision(enabled: true, profile: a, usableSentences: enough) == .run(a))
    }

    private struct Fixture {
        var database: AppDatabase
        var service: MeetingSummaryService
        var settings: AppSettings
    }

    private func fixture(profiles: [LLMProfile]) throws -> Fixture {
        let database = try AppDatabase.inMemory()
        let store = LLMProfileStore(database: database, secrets: InMemorySecretStore())
        for profile in profiles { try store.save(profile) }
        let settings = scratchSettings()
        let service = MeetingSummaryService(database: database, profileStore: store, settings: settings)
        service.makeProvider = { _ in FakeSummaryProvider() }
        return Fixture(database: database, service: service, settings: settings)
    }

    /// A finished session with `count` unflagged sentences and one flagged.
    private func session(_ database: AppDatabase, sentences count: Int) async throws -> UUID {
        let recorder = MeetingRecorder(database: database)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil)
        let id = try #require(recorder.currentSession?.id)
        for index in 0 ..< count {
            recorder.record(TranscriptSegment(text: index == 1 ? "We will send the notes." : "Sentence \(index).", language: "en",
                                              start: Double(index * 5), end: Double(index * 5 + 3)))
        }
        var flagged = TranscriptSegment(text: "Thank you.", language: "en", start: 999, end: 1000)
        flagged.flags = [.possibleHallucination]
        recorder.record(flagged)
        recorder.end()
        return id
    }

    private func state(_ fixture: Fixture, _ id: UUID) async throws -> MeetingSummaryState {
        try await fixture.database.writer.read { try AppDatabase.summaryState($0, sessionId: id) }
    }

    @Test func withoutAProfileTheFeatureIsUnavailable() async throws {
        let fixture = try fixture(profiles: [])
        fixture.settings.autoSummarize = true
        #expect(fixture.service.availability.profile == nil)
        let id = try await session(fixture.database, sentences: 20)
        fixture.service.sessionEnded(id)
        fixture.service.summarize(id)
        #expect(!fixture.service.isBusy(id))
        #expect(try await state(fixture, id).latest == nil)
    }

    @Test func choosingNoneTurnsSummariesOff() throws {
        let fixture = try fixture(profiles: [profile("A")])
        #expect(fixture.service.availability.profile?.name == "A")
        fixture.settings.summaryProfile = AppSettings.noSummaryProfile
        #expect(fixture.service.availability.profile == nil)
    }

    @Test func automaticRunIsOffByDefault() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        let id = try await session(fixture.database, sentences: 20)
        fixture.service.sessionEnded(id)
        #expect(!fixture.service.isBusy(id))
        #expect(try await state(fixture, id).latest == nil)
    }

    @Test func automaticRunSkipsShortMeetings() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        fixture.settings.autoSummarize = true
        let id = try await session(fixture.database, sentences: SummaryPrompt.minimumSentencesForAutoRun - 1)
        fixture.service.sessionEnded(id)
        await fixture.service.wait(for: id)
        #expect(try await state(fixture, id).latest == nil)
        #expect(!fixture.service.isBusy(id))
    }

    @Test func automaticRunWaitsForTranslationsThenSummarizes() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        fixture.settings.autoSummarize = true
        fixture.settings.targetLanguage = "zh-Hans"
        let id = try await session(fixture.database, sentences: SummaryPrompt.minimumSentencesForAutoRun)
        var pending = true
        fixture.service.sessionEnded(id) { pending }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.service.isBusy(id))
        #expect(fixture.service.waitingSessions == [id])
        #expect(try await state(fixture, id).latest == nil)
        pending = false
        await fixture.service.wait(for: id)
        #expect(fixture.service.waitingSessions.isEmpty)
        let done = try #require(try await state(fixture, id).done)
        #expect(done.status == .done)
        #expect(done.profileName == "A")
        #expect(done.model == "qwen3")
        #expect(done.language == "zh-Hans")
        #expect(done.promptVersion == SummaryPrompt.version)
        #expect(done.content?.actionItems.map(\.text) == ["We will send the notes."])
        #expect(!fixture.service.isBusy(id))
    }

    @Test func manualRunAndFailureAreStored() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        let id = try await session(fixture.database, sentences: 2)
        fixture.service.summarize(id)
        await fixture.service.wait(for: id)
        #expect(try await state(fixture, id).done != nil)

        fixture.service.makeProvider = { _ in ScriptedProvider { _, _ in .failure(LLMError.http(status: 401, message: "bad key")) } }
        fixture.service.summarize(id)
        await fixture.service.wait(for: id)
        let failed = try await state(fixture, id)
        #expect(failed.latest?.status == .failed)
        #expect(failed.latest?.error == "HTTP 401: bad key")
        #expect(failed.done != nil)
    }

    @Test func cancellingMarksTheRunFailed() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        let slow = ScriptedProvider { _, _ in .text("{}") }
        slow.delay = .seconds(10)
        fixture.service.makeProvider = { _ in slow }
        let id = try await session(fixture.database, sentences: 3)
        fixture.service.summarize(id)
        while slow.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        fixture.service.cancel(id)
        #expect(!fixture.service.isBusy(id))
        // The failure is written by a detached task; wait for it.
        var latest: MeetingSummaryRecord?
        for _ in 0 ..< 100 {
            latest = try await state(fixture, id).latest
            if latest?.status == .failed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(latest?.status == .failed)
    }

    @Test func emptyMeetingsReportAnError() async throws {
        let fixture = try fixture(profiles: [profile("A")])
        let id = try await session(fixture.database, sentences: 0)
        fixture.service.summarize(id)
        await fixture.service.wait(for: id)
        #expect(fixture.service.errorMessage != nil)
    }
}
