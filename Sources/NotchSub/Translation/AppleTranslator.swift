import Foundation
import Observation
import SwiftUI
import Translation

/// Apple'ın cihaz üstü (ücretsiz, çevrimdışı) çeviri motoru.
///
/// macOS 15'te `TranslationSession` yalnızca SwiftUI `.translationTask` ile alınabiliyor.
/// Bu yüzden bölmenin içinde görünmez bir `TranslationHost` view'ı oturumu açık tutar
/// ve `run(session:)` döngüsü kuyruktaki işleri sırayla çevirir.
@MainActor
@Observable
final class AppleTranslator {
    enum PackStatus: Equatable {
        case unknown, installed, notInstalled, unsupported, sameLanguage
    }

    /// 一次翻译的结果，附带实际使用的目标语言（翻译期间用户可能改了语言）。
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
    private(set) var isSessionActive = false

    private(set) var source: LanguageOption = .auto
    private(set) var target: LanguageOption = .system
    /// Bu Mac'te cihaz üstü çeviri yapılabilen hedef diller.
    private(set) var targetLanguages: [LanguageOption] = []

    @ObservationIgnored private var jobs: [Job] = []
    @ObservationIgnored private var partialJob: Job?

    func configure(source: LanguageOption, target: LanguageOption) {
        self.source = source
        self.target = target
        if source.baseCode == target.baseCode {
            configuration = nil
            packStatus = .sameLanguage
            // 不再需要翻译：排队的任务不会再执行，直接以失败结束。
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
            guard let code = language.languageCode?.identifier else { return nil }
            let id = code == "zh"
                ? (language.maximalIdentifier.contains("Hant") ? "zh-Hant" : "zh-Hans")
                : code
            return seen.insert(id).inserted ? LanguageOption(code: id) : nil
        }
        targetLanguages = options.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func refreshStatus() async {
        guard source.baseCode != target.baseCode else {
            packStatus = .sameLanguage
            return
        }
        // Otomatik kaynakta en sık kullanılan çift (İngilizce) için kontrol et.
        let from = source == .auto ? Locale.Language(identifier: "en") : source.localeLanguage
        let status = await LanguageAvailability().status(from: from, to: target.localeLanguage)
        switch status {
        case .installed: packStatus = .installed
        case .supported: packStatus = .notInstalled
        case .unsupported: packStatus = .unsupported
        @unknown default: packStatus = .unknown
        }
    }

    /// Konuşulan dil hedef dille aynıysa çeviri gerekmez.
    func needsTranslation(detectedLanguage: String?) -> Bool {
        guard configuration != nil, packStatus == .installed else { return false }
        if let detectedLanguage, detectedLanguage == target.baseCode { return false }
        return true
    }

    /// 只按语言判断是否需要翻译（不看 Apple 语言包是否已安装）。LLM 翻译用这个。
    func differsFromTarget(detectedLanguage: String?) -> Bool {
        guard source.baseCode != target.baseCode else { return false }
        if let detectedLanguage, detectedLanguage == target.baseCode { return false }
        return true
    }

    /// 翻译一句已确认的话。不会丢弃：即使积压也按顺序逐句翻译，保证会议记录完整。
    /// 换了目标语言时，尚未翻译的句子按新语言翻译（结果里带有实际目标语言）。
    func translate(_ text: String, completion: @escaping (Result?) -> Void) {
        jobs.append(Job(text: text, completion: completion))
    }

    /// Geçici metin: yalnızca en sonuncusu çevrilir.
    func translatePartial(_ text: String, completion: @escaping (String?) -> Void) {
        partialJob = Job(text: text) { completion($0?.text) }
    }

    /// 放弃临时文本的翻译（换语言时调用）；已确认句子的翻译保留。
    func cancelPartial() {
        partialJob = nil
    }

    /// 所有排队任务以失败结束。
    private func failPending() {
        let pending = jobs + (partialJob.map { [$0] } ?? [])
        jobs.removeAll()
        partialJob = nil
        for job in pending { job.completion(nil) }
    }

    func run(session: TranslationSession) async {
        isSessionActive = true
        defer { isSessionActive = false }
        while !Task.isCancelled {
            let job: Job
            if !jobs.isEmpty {
                job = jobs.removeFirst()
            } else if let partial = partialJob {
                partialJob = nil
                job = partial
            } else {
                try? await Task.sleep(for: .milliseconds(40))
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

/// Bölmenin içine yerleştirilen görünmez view; çeviri oturumunu canlı tutar.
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
