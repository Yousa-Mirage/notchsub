import Foundation
import GRDB
import Testing
@testable import NotchSub

/// Apple Translation stand-in: the language decides `differsFromTarget`, `packInstalled` adds the pack check of
/// `needsTranslation`, and confirmed-sentence translations wait until `finishTranslations()`.
@MainActor
final class FakeAppleTranslator: AppleTranslating {
    var packInstalled = true
    private(set) var configured: [[String]] = []
    private(set) var cancelledPartials = 0
    private(set) var requests: [String] = []
    private var pending: [(String, (AppleTranslator.Result?) -> Void)] = []

    func configure(source: LanguageOption, target: LanguageOption) { configured.append([source.code, target.code]) }
    func differsFromTarget(detectedLanguage: String?) -> Bool { detectedLanguage != "zh" }
    func needsTranslation(detectedLanguage: String?) -> Bool { packInstalled && differsFromTarget(detectedLanguage: detectedLanguage) }
    func translatePartial(_ text: String, completion: @escaping (String?) -> Void) { completion("partial: \(text)") }
    func cancelPartial() { cancelledPartials += 1 }

    func translate(_ text: String, completion: @escaping (AppleTranslator.Result?) -> Void) {
        requests.append(text)
        pending.append((text, completion))
    }

    func finishTranslations() {
        let pending = pending
        self.pending = []
        for (text, completion) in pending { completion(AppleTranslator.Result(text: "apple: \(text)", targetLanguage: "zh-Hans")) }
    }
}

/// LLM translation stand-in: keeps the requests so a test can stream chunks and complete them.
@MainActor
final class FakeLLMRouter: LLMRouting {
    struct Request {
        var text: String
        var onPartial: @MainActor (String) -> Void
        var completion: @MainActor (LLMTranslationRouter.Outcome) -> Void
    }

    var onTransition: ((LLMCircuitBreaker.Transition) -> Void)?
    private(set) var requests: [Request] = []
    private(set) var network: [Bool] = []

    func translate(
        _ text: String,
        onPartial: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (LLMTranslationRouter.Outcome) -> Void
    ) {
        requests.append(Request(text: text, onPartial: onPartial, completion: completion))
    }

    func networkChanged(available: Bool) { network.append(available) }
}

/// A `SubtitleFlow` wired to a real `TranslationCoordinator` and an in-memory `MeetingRecorder`, with fake translators.
@MainActor
struct TranslationFixture {
    let settings: AppSettings
    let store = SubtitleStore()
    let database: AppDatabase
    let recorder: MeetingRecorder
    let catalog: LLMProfileCatalog
    let apple = FakeAppleTranslator()
    /// The routers the coordinator created, oldest first.
    let routers = Routers()
    let translation: TranslationCoordinator
    let flow: SubtitleFlow

    @MainActor final class Routers {
        var all: [FakeLLMRouter] = []
        var last: FakeLLMRouter? { all.last }
    }

    init(profiles: [LLMProfile] = []) throws {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        settings = AppSettings(defaults: defaults)
        settings.sourceLanguage = "en"
        settings.targetLanguage = "zh-Hans"
        database = try AppDatabase.inMemory()
        let profileStore = LLMProfileStore(database: database, secrets: InMemorySecretStore())
        for profile in profiles { try profileStore.save(profile) }
        catalog = LLMProfileCatalog(store: profileStore)
        recorder = MeetingRecorder(database: database, audioDirectory: FileManager.default.temporaryDirectory)
        let routers = routers
        translation = TranslationCoordinator(
            settings: settings, store: store, apple: apple, catalog: catalog, database: database, recorder: recorder
        ) { _ in
            let router = FakeLLMRouter()
            routers.all.append(router)
            return router
        }
        flow = SubtitleFlow(store: store, recorder: recorder, translation: translation)
        store.isCapturing = true
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil)
    }

    static func profile(_ name: String = "Local") -> LLMProfile {
        var profile = LLMPreset.all.first { $0.id == "ollama" }!.makeProfile()
        profile.name = name
        profile.model = "qwen3"
        return profile
    }

    func useLLM(_ profile: LLMProfile) {
        settings.translationEngine = .llm(profile.id)
        translation.reconfigure()
    }

    /// The recorded translations as (segment text, engine, translation).
    func recordedTranslations() async throws -> [[String]] {
        await recorder.flush()
        return try await database.writer.read { db in
            let segments = try SegmentRecord.fetchAll(db)
            return try TranslationRecord.fetchAll(db).map { translation in
                let segment = segments.first { $0.id == translation.segmentId }
                return [segment?.original ?? "?", translation.engine, translation.text]
            }
        }
    }
}

@MainActor
@Suite struct SubtitleFlowTests {
    private func segment(_ text: String, language: String? = "en", flags: SegmentFlags = []) -> TranscriptSegment {
        TranscriptSegment(text: text, language: language, start: 1, end: 2, flags: flags)
    }

    @Test func flaggedSegmentsAreRecordedButNeitherShownNorTranslated() async throws {
        let fixture = try TranslationFixture()
        fixture.flow.updatePartial(segment("Thank you.", flags: [.possibleHallucination]))
        #expect(fixture.store.partialOriginal.isEmpty)

        fixture.flow.confirm(segment("Thank you.", flags: [.possibleHallucination]))
        #expect(fixture.store.lines.isEmpty)
        #expect(fixture.apple.requests.isEmpty)
        await fixture.recorder.flush()
        let segments = try await fixture.database.writer.read { try SegmentRecord.fetchAll($0) }
        #expect(segments.map(\.original) == ["Thank you."])
        #expect(segments.first?.flags == [.possibleHallucination])
    }

    @Test func partialTranslationIsShownUntilTheFinalOneArrives() async throws {
        let fixture = try TranslationFixture()
        fixture.flow.updatePartial(segment("Hello there."))
        #expect(fixture.store.partialOriginal == "Hello there.")
        #expect(fixture.store.partialTranslation == "partial: Hello there.")

        fixture.flow.confirm(segment("Hello there."))
        #expect(fixture.store.partialOriginal.isEmpty)
        #expect(fixture.store.lines.map(\.translation) == ["partial: Hello there."])

        fixture.apple.finishTranslations()
        #expect(fixture.store.lines.map(\.translation) == ["apple: Hello there."])
        #expect(try await fixture.recordedTranslations() == [["Hello there.", "apple", "apple: Hello there."]])
    }

    @Test func partialTranslationOfOtherTextIsNotCarriedOver() throws {
        let fixture = try TranslationFixture()
        fixture.flow.updatePartial(segment("Hello"))
        fixture.flow.confirm(segment("Something else."))
        #expect(fixture.store.lines.map(\.translation) == [nil])
        // The partial result still belongs to another sentence.
        #expect(fixture.store.partialOriginal == "Hello")
    }

    @Test func sameLanguageIsNotTranslated() throws {
        let fixture = try TranslationFixture()
        fixture.flow.confirm(segment("你好。", language: "zh"))
        #expect(fixture.store.lines.map(\.needsTranslation) == [false])
        #expect(fixture.apple.requests.isEmpty)
    }

    @Test func withAnLLMOnlyTheLanguageDecidesWhetherALineIsTranslated() throws {
        let fixture = try TranslationFixture(profiles: [TranslationFixture.profile()])
        // As stored (dates lose precision in the database).
        let profile = try #require(fixture.catalog.profiles.first)
        fixture.apple.packInstalled = false

        // Apple only: no language pack, no translation.
        fixture.flow.confirm(segment("One."))
        #expect(fixture.store.lines.last?.needsTranslation == false)

        // With an LLM the pack doesn't matter for confirmed sentences, but partial text still needs it.
        fixture.useLLM(profile)
        fixture.flow.updatePartial(segment("Two"))
        #expect(fixture.store.partialNeedsTranslation == false)
        #expect(fixture.store.partialTranslation == nil)
        fixture.flow.confirm(segment("Two."))
        #expect(fixture.store.lines.last?.needsTranslation == true)
        #expect(fixture.routers.last?.requests.map(\.text) == ["Two."])
    }

    @Test func fallbackIsRecordedWithTheEngineThatTranslated() async throws {
        let fixture = try TranslationFixture(profiles: [TranslationFixture.profile()])
        // As stored (dates lose precision in the database).
        let profile = try #require(fixture.catalog.profiles.first)
        fixture.useLLM(profile)
        let router = try #require(fixture.routers.last)

        fixture.flow.confirm(segment("By the LLM."))
        fixture.flow.confirm(segment("By Apple."))
        router.requests[0].completion(.translated(LLMTranslator.Success(
            text: "llm: By the LLM.", engineID: profile.engineID, model: "qwen3", targetLanguage: "zh-Hans", latencyMs: 300, fromCache: false
        )))
        router.requests[1].completion(.fallback)
        #expect(fixture.apple.requests == ["By Apple."])
        fixture.apple.finishTranslations()

        #expect(fixture.store.lines.map(\.translation) == ["llm: By the LLM.", "apple: By Apple."])
        let recorded = try await fixture.recordedTranslations().sorted { $0[0] < $1[0] }
        #expect(recorded == [
            ["By Apple.", "apple", "apple: By Apple."],
            ["By the LLM.", profile.engineID, "llm: By the LLM."],
        ])
    }

    @Test func lateStreamingChunksDontOverwriteTheFinalTranslation() throws {
        let fixture = try TranslationFixture(profiles: [TranslationFixture.profile()])
        // As stored (dates lose precision in the database).
        let profile = try #require(fixture.catalog.profiles.first)
        fixture.useLLM(profile)
        let router = try #require(fixture.routers.last)

        fixture.flow.confirm(segment("Streaming."))
        let request = router.requests[0]
        #expect(fixture.translation.hasStreamingTranslations)
        request.onPartial("流")
        #expect(fixture.store.lines.map(\.translation) == ["流"])

        request.completion(.translated(LLMTranslator.Success(
            text: "流式。", engineID: profile.engineID, model: "qwen3", targetLanguage: "zh-Hans", latencyMs: 10, fromCache: false
        )))
        #expect(!fixture.translation.hasStreamingTranslations)
        request.onPartial("流式（迟到）")
        #expect(fixture.store.lines.map(\.translation) == ["流式。"])
    }

    @Test func finishPartialKeepsTheLastHalfSentence() throws {
        let fixture = try TranslationFixture()
        fixture.flow.updatePartial(segment("Unfinished"))
        fixture.flow.finishPartial()
        #expect(fixture.store.lines.map(\.original) == ["Unfinished"])
        #expect(fixture.store.partialOriginal.isEmpty)
    }
}

@MainActor
@Suite struct TranslationCoordinatorTests {
    @Test func deletedProfileFallsBackToApple() throws {
        let fixture = try TranslationFixture()
        fixture.settings.translationEngine = .llm(UUID())
        fixture.translation.reconfigure()
        #expect(fixture.settings.translationEngine == .apple)
        #expect(fixture.store.llmTranslation == .off)
        #expect(fixture.routers.all.isEmpty)
    }

    @Test func aNewRouterStartsOfflineWhenTheNetworkIsDown() throws {
        let fixture = try TranslationFixture(profiles: [TranslationFixture.profile()])
        // As stored (dates lose precision in the database).
        let profile = try #require(fixture.catalog.profiles.first)
        fixture.translation.reconfigure()
        fixture.translation.networkChanged(available: false)

        fixture.useLLM(profile)
        #expect(fixture.routers.last?.network == [false])
        #expect(fixture.store.llmTranslation == .active(profile))

        // Any reconfiguration builds a fresh router, which also learns the network is down.
        fixture.translation.networkChanged(available: true)
        fixture.translation.reconfigure()
        #expect(fixture.routers.all.count == 2)
        #expect(fixture.routers.last?.network == [])
    }

    @Test func appleIsReconfiguredOnlyWhenTheLanguagesChange() throws {
        let fixture = try TranslationFixture()
        fixture.translation.reconfigure()
        fixture.translation.reconfigure()
        #expect(fixture.apple.configured == [["en", "zh-Hans"]])
        #expect(fixture.apple.cancelledPartials == 0)

        fixture.settings.targetLanguage = "ja"
        fixture.translation.reconfigure()
        #expect(fixture.apple.configured == [["en", "zh-Hans"], ["en", "ja"]])
        #expect(fixture.apple.cancelledPartials == 1)
    }

    @Test func suspensionNoticeOutlivesListeningRunsUntilReconfigured() throws {
        let fixture = try TranslationFixture(profiles: [TranslationFixture.profile()])
        // As stored (dates lose precision in the database).
        let profile = try #require(fixture.catalog.profiles.first)
        fixture.useLLM(profile)
        let router = try #require(fixture.routers.last)

        router.onTransition?(.paused(.offline, retryAfter: nil))
        #expect(fixture.store.llmTranslation == .paused(profile, .offline))
        router.onTransition?(.suspended("401"))
        #expect(fixture.store.llmTranslation == .suspended(profile))
        #expect(fixture.store.primaryNotice?.source == .llmConfiguration)

        fixture.store.clearTransientNotices()
        #expect(fixture.store.primaryNotice?.source == .llmConfiguration)

        fixture.translation.reconfigure()
        #expect(fixture.store.primaryNotice == nil)
        #expect(fixture.store.llmTranslation == .active(profile))
        // Transitions from the replaced router are ignored.
        router.onTransition?(.resumed)
        #expect(fixture.store.llmTranslation == .active(profile))
    }
}
