import Foundation
import os

/// The speech recognition engine chosen in Settings. Raw values are the engine ids recorded with a session.
enum TranscriptionEngineKind: String, CaseIterable, Identifiable, Sendable {
    case whisper
    case speech

    var id: String { rawValue }

    var name: LocalizedStringResource {
        switch self {
        case .whisper: "Whisper"
        case .speech: "Apple Speech"
        }
    }

    static let `default`: TranscriptionEngineKind = .whisper
}

/// Why Whisper runs although Apple Speech is selected.
enum TranscriptionFallback: Equatable, Sendable {
    /// Apple Speech can't detect the language; the spoken language is set to "Detect automatically".
    case automaticLanguage
    /// Apple Speech has no model for this language (or this Mac can't run it).
    case unsupportedLanguage(String)

    var message: String {
        switch self {
        case .automaticLanguage:
            String(localized: "Apple Speech can’t detect the language automatically, so Whisper is used. Choose a spoken language to use Apple Speech.")
        case let .unsupportedLanguage(code):
            String(localized: "Apple Speech doesn’t support \(LanguageOption(code: code).name), so Whisper is used.")
        }
    }
}

/// Which engine runs and with what model.
enum TranscriptionPlan: Equatable, Sendable {
    case whisper(variant: String, fallback: TranscriptionFallback?)
    case speech(locale: Locale)

    var kind: TranscriptionEngineKind {
        switch self {
        case .whisper: .whisper
        case .speech: .speech
        }
    }

    var fallback: TranscriptionFallback? {
        if case let .whisper(_, fallback) = self { return fallback }
        return nil
    }
}

/// Creates the transcription engine for the current settings.
///
/// Owns the `WhisperEngine`, which is loaded only when a plan needs Whisper (selected, or the fallback for
/// Apple Speech) and unloaded when Apple Speech takes over.
final class TranscriptionEngineFactory: Sendable {
    struct Request: Equatable, Sendable {
        var preference: TranscriptionEngineKind
        /// Source-language code; `nil` for automatic detection.
        var language: String?
        var whisperVariant: String
    }

    enum FactoryError: LocalizedError {
        case whisperFailed(String?)

        var errorDescription: String? {
            switch self {
            case let .whisperFailed(message): message ?? String(localized: "The Whisper model couldn’t be loaded.")
            }
        }
    }

    let whisper: WhisperEngine

    init(whisper: WhisperEngine = WhisperEngine()) {
        self.whisper = whisper
    }

    /// The decision itself: Apple Speech when it is selected and has a locale for the language, Whisper otherwise.
    /// - Parameter speechLocale: The Apple Speech locale for `request.language` (`nil` if unsupported).
    static func plan(for request: Request, speechLocale: Locale?) -> TranscriptionPlan {
        switch request.preference {
        case .whisper:
            return .whisper(variant: request.whisperVariant, fallback: nil)
        case .speech:
            guard let language = request.language else {
                return .whisper(variant: request.whisperVariant, fallback: .automaticLanguage)
            }
            guard let speechLocale else {
                return .whisper(variant: request.whisperVariant, fallback: .unsupportedLanguage(language))
            }
            return .speech(locale: speechLocale)
        }
    }

    func plan(for request: Request) async -> TranscriptionPlan {
        let locale = request.preference == .speech ? await SpeechAssets.locale(for: request.language) : nil
        return Self.plan(for: request, speechLocale: locale)
    }

    /// The Apple Speech locale for the microphone channel, or `nil` to share the system channel's Whisper model.
    ///
    /// The microphone uses Apple Speech when the system channel does, or when NotchSub has already reserved the
    /// spoken language's speech asset (nothing is downloaded for it). Otherwise the system plan is Whisper and the
    /// microphone shares that model. So Whisper is never needed by the microphone while the system channel is on
    /// Apple Speech (and Whisper is unloaded).
    /// - Parameters:
    ///   - speechLocale: The Apple Speech locale for the spoken language (`nil` if automatic or unsupported).
    ///   - reserved: Whether NotchSub has reserved `speechLocale`'s asset.
    static func microphoneLocale(systemPlan: TranscriptionPlan, speechLocale: Locale?, reserved: Bool) -> Locale? {
        if case let .speech(locale) = systemPlan { return locale }
        return reserved ? speechLocale : nil
    }

    func microphoneLocale(systemPlan: TranscriptionPlan, language: String?) async -> Locale? {
        if case let .speech(locale) = systemPlan { return locale }
        guard let locale = await SpeechAssets.locale(for: language) else { return nil }
        let reserved = await SpeechAssets.status(for: locale) == .installed
        return Self.microphoneLocale(systemPlan: systemPlan, speechLocale: locale, reserved: reserved)
    }

    /// The microphone channel's engine (see `microphoneLocale(systemPlan:language:)`).
    func makeMicrophoneEngine(locale: Locale?, buffer: SampleBuffer) -> any TranscriptionEngine {
        if let locale { return SpeechAnalyzerEngine(locale: locale, buffer: buffer) }
        return WhisperStreamingEngine(engine: whisper, buffer: buffer)
    }

    /// Gets the plan's engine ready: loads the Whisper model (downloading it if needed), or reserves and if needed
    /// downloads the Apple speech asset. `onState` reports progress and may be called from any thread.
    func makeEngine(
        for plan: TranscriptionPlan,
        buffer: SampleBuffer,
        endpoint: String = ModelHub.defaultEndpoint,
        onState: @escaping @Sendable (EngineState) -> Void
    ) async throws -> any TranscriptionEngine {
        switch plan {
        case let .whisper(variant, _):
            if whisper.loadedVariant != variant {
                let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
                await whisper.load(variant: variant, endpoint: endpoint) { state in
                    switch state {
                    case let .failed(message): failure.withLock { $0 = message }
                    case .ready: break
                    default: onState(state)
                    }
                }
                guard whisper.loadedVariant == variant else {
                    throw FactoryError.whisperFailed(failure.withLock { $0 })
                }
            }
            return WhisperStreamingEngine(engine: whisper, buffer: buffer)
        case let .speech(locale):
            // Whisper isn't needed any more; free its memory.
            whisper.unload()
            try await SpeechAssets.install(locale) { fraction in onState(.downloading(fraction)) }
            return SpeechAnalyzerEngine(locale: locale, buffer: buffer)
        }
    }
}

extension TranscriptionEngineFactory.Request {
    @MainActor
    init(settings: AppSettings) {
        self.init(
            preference: settings.transcriptionEngine,
            language: settings.source.recognitionCode,
            whisperVariant: settings.modelVariant
        )
    }
}
