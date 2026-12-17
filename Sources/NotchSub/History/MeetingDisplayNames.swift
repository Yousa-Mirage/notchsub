import Foundation

/// Friendly names for what a meeting record stores as ids (engine ids, Whisper variants, locales, AI service ids),
/// for the Meeting Records window. Unknown ids are shown as they are.
@MainActor
enum MeetingDisplayNames {
    /// "Whisper · Large v3 Turbo (compressed)", "Apple Speech · English (United States)".
    static func speechRecognition(engine: String, model: String?) -> String {
        let engineName: String? = switch engine {
        case WhisperEngine.engineID: String(localized: TranscriptionEngineKind.whisper.name)
        case SpeechAnalyzerEngine.engineID: String(localized: TranscriptionEngineKind.speech.name)
        default: nil
        }
        guard let model, !model.isEmpty else { return engineName ?? engine }
        let modelName = switch engine {
        case WhisperEngine.engineID: ModelManager.displayName(for: model)
        case SpeechAnalyzerEngine.engineID: SpeechAssetManager.displayName(for: Locale(identifier: model))
        default: model
        }
        return [engineName ?? engine, modelName].joined(separator: " · ")
    }

    /// "Apple Translation", or the AI service's name ("Ollama · qwen3:8b"); a deleted service shows its model.
    static func translation(engine: String, model: String, profiles: [LLMProfile]) -> String {
        if engine == AppleTranslator.engineID { return String(localized: "Apple Translation") }
        let profile = profiles.first { $0.engineID == engine }
        let name = profile?.name ?? String(localized: "AI service")
        return model.isEmpty ? name : "\(name) · \(model)"
    }

    /// The translation engines of a transcript, in order of first use.
    static func translations(of lines: [TranscriptLine], profiles: [LLMProfile]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for translation in lines.compactMap(\.translation) {
            let name = Self.translation(engine: translation.engine, model: translation.model, profiles: profiles)
            if seen.insert(name).inserted { names.append(name) }
        }
        return names
    }

    /// "English → Chinese, Simplified"; "Detect automatically" when the spoken language was detected.
    static func languages(source: String?, target: String?) -> String {
        let sourceName = source.map { LanguageOption(code: $0).name } ?? LanguageOption.auto.name
        guard let target else { return sourceName }
        return String(localized: "\(sourceName) → \(LanguageOption(code: target).name)")
    }
}
