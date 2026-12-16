import Foundation
import Testing
@testable import NotchSub

@Suite struct TranscriptionEngineFactoryTests {
    private func request(_ preference: TranscriptionEngineKind, _ language: String?) -> TranscriptionEngineFactory.Request {
        .init(preference: preference, language: language, whisperVariant: "small")
    }

    private let enUS = Locale(identifier: "en_US")

    @Test func whisperWhenSelected() {
        #expect(TranscriptionEngineFactory.plan(for: request(.whisper, "en"), speechLocale: enUS)
            == .whisper(variant: "small", fallback: nil))
        #expect(TranscriptionEngineFactory.plan(for: request(.whisper, nil), speechLocale: nil)
            == .whisper(variant: "small", fallback: nil))
    }

    @Test func appleSpeechForASupportedLanguage() {
        let plan = TranscriptionEngineFactory.plan(for: request(.speech, "en"), speechLocale: enUS)
        #expect(plan == .speech(locale: enUS))
        #expect(plan.kind == .speech)
        #expect(plan.fallback == nil)
    }

    @Test func fallsBackToWhisperForAutomaticLanguage() {
        let plan = TranscriptionEngineFactory.plan(for: request(.speech, nil), speechLocale: nil)
        #expect(plan == .whisper(variant: "small", fallback: .automaticLanguage))
        #expect(plan.kind == .whisper)
    }

    @Test func fallsBackToWhisperForAnUnsupportedLanguage() {
        #expect(TranscriptionEngineFactory.plan(for: request(.speech, "tr"), speechLocale: nil)
            == .whisper(variant: "small", fallback: .unsupportedLanguage("tr")))
    }

    @Test func engineKindsMatchTheRecordedEngineIDs() {
        #expect(TranscriptionEngineKind.whisper.rawValue == WhisperEngine.engineID)
        #expect(TranscriptionEngineKind.speech.rawValue == SpeechAnalyzerEngine.engineID)
    }

    @Test func enginesReportTheirIDs() {
        let speech = SpeechAnalyzerEngine(locale: enUS, buffer: SampleBuffer())
        #expect(speech.engineID == "speech")
        #expect(speech.modelID == "en-US")
        let whisper = WhisperStreamingEngine(engine: WhisperEngine(), buffer: SampleBuffer())
        #expect(whisper.engineID == "whisper")
        #expect(whisper.modelID == nil)
    }
    @Test func microphoneFollowsAppleSpeechOnTheSystemChannel() {
        let plan = TranscriptionPlan.speech(locale: enUS)
        #expect(TranscriptionEngineFactory.microphoneLocale(systemPlan: plan, speechLocale: enUS, reserved: false) == enUS)
    }

    @Test func microphoneUsesAReservedSpeechAssetWhileTheSystemChannelUsesWhisper() {
        let plan = TranscriptionPlan.whisper(variant: "small", fallback: nil)
        #expect(TranscriptionEngineFactory.microphoneLocale(systemPlan: plan, speechLocale: enUS, reserved: true) == enUS)
        // Not reserved (nothing is downloaded for the microphone), automatic or unsupported language: share Whisper.
        #expect(TranscriptionEngineFactory.microphoneLocale(systemPlan: plan, speechLocale: enUS, reserved: false) == nil)
        #expect(TranscriptionEngineFactory.microphoneLocale(systemPlan: plan, speechLocale: nil, reserved: false) == nil)
    }

    @Test func microphoneEngineMatchesItsLocale() {
        let factory = TranscriptionEngineFactory()
        #expect(factory.makeMicrophoneEngine(locale: enUS, buffer: SampleBuffer()).engineID == SpeechAnalyzerEngine.engineID)
        #expect(factory.makeMicrophoneEngine(locale: nil, buffer: SampleBuffer()).engineID == WhisperEngine.engineID)
    }
}
