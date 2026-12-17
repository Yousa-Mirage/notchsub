import Foundation
import Observation
import SwiftUI
import Translation

/// Apple's on-device (free, offline) translation engine.
///
/// The session comes from SwiftUI's `.translationTask`, which also asks the user to download a missing language pack.
/// An invisible `TranslationHost` view in the notch panel keeps the session open, and the `run(session:)` loop
/// translates queued jobs in order. The loop sleeps while there is nothing to translate.
@MainActor
@Observable
final class AppleTranslator {
    /// Recorded as `TranslationRecord.engine`; also the stored value of `TranslationEngineChoice.apple`.
    nonisolated static let engineID = "apple"

    enum PackStatus: Equatable {
        case unknown, installed, notInstalled, unsupported, sameLanguage
    }

    /// Result of one translation, with the target language actually used (the user may change the language during translation).
    struct Result: Equatable {
        let text: String
        let targetLanguage: String
    }

    private struct Job {
        let text: String
        let completion: (Result?) -> Void
    }

    private(set) var configuration: TranslationSession.Configuration?
    private(set) var packStatus: PackStatus = .unknown

    private(set) var source: LanguageOption = .auto
    private(set) var target: LanguageOption = .system
    /// Target languages that can be translated on-device on this Mac.
    private(set) var targetLanguages: [LanguageOption] = []

    @ObservationIgnored private var jobs: [Job] = []
    @ObservationIgnored private var partialJob: Job?
    /// Wakes `run(session:)` when a job is queued.
    @ObservationIgnored private let work = WorkSignal()

    func configure(source: LanguageOption, target: LanguageOption) {
        self.source = source
        self.target = target
        if source.baseCode == target.baseCode {
            configuration = nil
            packStatus = .sameLanguage
            // Translation is no longer needed: queued jobs will not run and end as failures.
            failPending()
            return
        }
        let newConfig = TranslationSession.Configuration(
            source: source == .auto ? nil : source.localeLanguage,
            target: target.localeLanguage
        )
        if configuration != newConfig {
            configuration = newConfig
        }
        Task { await refreshStatus() }
    }

    func loadTargetLanguages() async {
        var seen = Set<String>()
        let options = await LanguageAvailability().supportedLanguages.compactMap { language -> LanguageOption? in
            guard let option = LanguageOption(language: language) else { return nil }
            return seen.insert(option.code).inserted ? option : nil
        }
        targetLanguages = options.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func refreshStatus() async {
        guard source.baseCode != target.baseCode else {
            packStatus = .sameLanguage
            return
        }
        let from = source == .auto ? Self.representativeSource(for: target) : source.localeLanguage
        let status = await LanguageAvailability().status(from: from, to: target.localeLanguage)
        switch status {
        case .installed: packStatus = .installed
        case .supported: packStatus = .notInstalled
        case .unsupported: packStatus = .unsupported
        @unknown default: packStatus = .unknown
        }
    }

    /// With a detected spoken language, the pair whose status stands for the setup: English (the most common
    /// meeting language), or, when the target is English, the user's own language (Chinese if that is English too).
    nonisolated static func representativeSource(
        for target: LanguageOption, preferred: Locale.Language = Locale.current.language
    ) -> Locale.Language {
        let candidates = [Locale.Language(identifier: "en"), preferred, Locale.Language(identifier: "zh-Hans")]
        return candidates.first { $0.languageCode?.identifier != target.baseCode } ?? candidates[0]
    }

    /// No translation is needed if the spoken language equals the target language.
    func needsTranslation(detectedLanguage: String?) -> Bool {
        guard configuration != nil, packStatus == .installed else { return false }
        if let detectedLanguage, detectedLanguage == target.baseCode { return false }
        return true
    }

    /// Decides whether translation is needed by language only (ignores whether the Apple language pack is installed). Used for LLM translation.
    func differsFromTarget(detectedLanguage: String?) -> Bool {
        guard source.baseCode != target.baseCode else { return false }
        if let detectedLanguage, detectedLanguage == target.baseCode { return false }
        return true
    }

    /// Translates one confirmed sentence. Never dropped: even with a backlog, sentences are translated one by one in order, keeping the meeting notes complete.
    /// If the target language changed, sentences not yet translated are translated into the new language (the result carries the actual target language).
    func translate(_ text: String, completion: @escaping (Result?) -> Void) {
        jobs.append(Job(text: text, completion: completion))
        work.signal()
    }

    /// Partial text: only the most recent one is translated.
    func translatePartial(_ text: String, completion: @escaping (String?) -> Void) {
        partialJob = Job(text: text) { completion($0?.text) }
        work.signal()
    }

    /// Abandons translation of partial text (called when the language changes); translation of confirmed sentences is kept.
    func cancelPartial() {
        partialJob = nil
    }

    /// All queued jobs end as failures.
    private func failPending() {
        let pending = jobs + (partialJob.map { [$0] } ?? [])
        jobs.removeAll()
        partialJob = nil
        for job in pending { job.completion(nil) }
    }

    func run(session: TranslationSession) async {
        while !Task.isCancelled {
            let job: Job
            if !jobs.isEmpty {
                job = jobs.removeFirst()
            } else if let partial = partialJob {
                partialJob = nil
                job = partial
            } else {
                await work.wait()
                continue
            }
            do {
                let response = try await session.translate(job.text)
                job.completion(Result(text: response.targetText, targetLanguage: target.code))
            } catch {
                job.completion(nil)
            }
        }
    }
}

/// An invisible view placed inside the split; keeps the translation session alive.
struct TranslationHost: View {
    let translator: AppleTranslator

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .translationTask(translator.configuration) { session in
                await translator.run(session: session)
            }
    }
}
