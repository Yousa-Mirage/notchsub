import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct MeetingDisplayNamesTests {
    @Test func speechRecognitionShowsTheModelName() {
        #expect(MeetingDisplayNames.speechRecognition(engine: "whisper", model: "openai_whisper-small_216MB") == "Whisper · Small")
        // An imported model has no friendly name: its folder name is shown.
        #expect(MeetingDisplayNames.speechRecognition(engine: "whisper", model: "my-model") == "Whisper · my-model")
        #expect(MeetingDisplayNames.speechRecognition(engine: "whisper", model: nil) == "Whisper")
        let locale = SpeechAssetManager.displayName(for: Locale(identifier: "en-US"))
        #expect(MeetingDisplayNames.speechRecognition(engine: "speech", model: "en-US") == "Apple Speech · \(locale)")
        // An unknown engine is shown as stored.
        #expect(MeetingDisplayNames.speechRecognition(engine: "future", model: "x") == "future · x")
    }

    @Test func translationNamesTheAIService() {
        var profile = LLMPreset.all.first { $0.id == "ollama" }!.makeProfile()
        profile.name = "Home Ollama"
        #expect(MeetingDisplayNames.translation(engine: "apple", model: "", profiles: [profile]) == "Apple Translation")
        #expect(MeetingDisplayNames.translation(engine: profile.engineID, model: "qwen3:8b", profiles: [profile]) == "Home Ollama · qwen3:8b")
        // The service was deleted since.
        #expect(MeetingDisplayNames.translation(engine: "llm:\(UUID().uuidString)", model: "qwen3:8b", profiles: [profile]) == "AI service · qwen3:8b")
    }

    @Test func translationsAreListedOnceInOrderOfUse() {
        let session = UUID()
        func line(_ engine: String?) -> TranscriptLine {
            let segment = SegmentRecord(
                id: UUID(), sessionId: session, channel: .remote, startMs: 0, endMs: 1000,
                original: "Hi", language: "en", flags: [], revision: .live, createdAt: Date()
            )
            let translation = engine.map {
                TranslationRecord(segmentId: segment.id, engine: $0, model: "", targetLanguage: "tr", text: "Merhaba", latencyMs: nil, createdAt: Date())
            }
            return TranscriptLine(segment: segment, translation: translation)
        }
        let names = MeetingDisplayNames.translations(of: [line("apple"), line(nil), line("llm:x"), line("apple")], profiles: [])
        #expect(names == ["Apple Translation", "AI service"])
    }

    @Test func languagesUseNames() {
        let english = LanguageOption(code: "en").name
        let turkish = LanguageOption(code: "tr").name
        #expect(MeetingDisplayNames.languages(source: "en", target: "tr") == "\(english) → \(turkish)")
        #expect(MeetingDisplayNames.languages(source: nil, target: "tr") == "\(LanguageOption.auto.name) → \(turkish)")
    }
}
